#!/usr/bin/env bash
# Bring the whole Gitea platform up on a local kind cluster, or tear it down.
#
#   ./bootstrap.sh up       create / update everything (safe to run again)
#   ./bootstrap.sh status   show nodes and pods
#   ./bootstrap.sh down     delete the cluster (keeps .secrets/)
#   ./bootstrap.sh purge    delete the cluster and .secrets/
#
# Runs on macOS, Linux and Windows (inside WSL 2). Needs: docker, kind, kubectl, helm, openssl.
set -euo pipefail

cd "$(dirname "$0")"
# shellcheck source=VERSIONS.env
source ./VERSIONS.env

CLUSTER="gitea-lab"
CONTEXT="kind-${CLUSTER}"
SECRETS_DIR=".secrets"
CALICO_BASE="https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests"

log()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[33m    ! %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

kc() { kubectl --context "$CONTEXT" "$@"; }

check_tools() {
  log "Checking tools"
  local missing=0
  for t in docker kind kubectl helm openssl; do
    if command -v "$t" >/dev/null 2>&1; then
      info "$t: found"
    else
      warn "$t: NOT FOUND"
      missing=1
    fi
  done
  [ "$missing" -eq 0 ] || die "install the missing tools (see README.md) and run again"
  docker info >/dev/null 2>&1 || die "docker is installed but not running"
}

create_cluster() {
  log "Cluster"
  if grep -qx "$CLUSTER" <<< "$(kind get clusters 2>/dev/null)"; then
    info "kind cluster '$CLUSTER' already exists"
  else
    if [ -n "${KIND_NODE_IMAGE}" ]; then
      kind create cluster --config cluster/kind.yaml --image "$KIND_NODE_IMAGE"
    else
      kind create cluster --config cluster/kind.yaml
    fi
  fi
  kubectl config use-context "$CONTEXT" >/dev/null
}

install_calico() {
  log "Calico CNI ${CALICO_VERSION}"
  if kc get namespace calico-system >/dev/null 2>&1; then
    info "already installed"
  else
    local minor crds
    minor="$(kc get --raw /version | sed -n 's/.*"minor": *"\([0-9]*\).*/\1/p')"
    if [ "${minor:-0}" -ge 36 ]; then
      crds="v3_projectcalico_org.yaml"
    else
      crds="v3_projectcalico_org-v1beta1.yaml"
    fi
    kc create -f "${CALICO_BASE}/${crds}"
    kc create -f "${CALICO_BASE}/tigera-operator.yaml"
    kc create -f "${CALICO_BASE}/custom-resources.yaml"
  fi
  info "waiting for all nodes to be Ready (up to 10 minutes)"
  kc wait --for=condition=Ready nodes --all --timeout=600s
}

prepare_nodes() {
  log "Reserving the data node"
  kc taint nodes -l tier=data dedicated=data:NoSchedule --overwrite
}

helm_repos() {
  log "Helm repositories"
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
  helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ >/dev/null 2>&1 || true
  helm repo update >/dev/null
}

gen_secret() {   # gen_secret <file> <command...>   (no trailing newline: values are read from files)
  local f="${SECRETS_DIR}/$1"; shift
  [ -s "$f" ] || "$@" | tr -d '\n' > "$f"
}

generate_secrets() {
  log "Generating secrets and certificates into ${SECRETS_DIR}/ (git-ignored)"
  mkdir -p "$SECRETS_DIR"
  chmod 700 "$SECRETS_DIR"
  gen_secret postgres-password      openssl rand -hex 24
  gen_secret gitea-secret-key       openssl rand -hex 32
  gen_secret gitea-internal-token   openssl rand -hex 48
  gen_secret gitea-metrics-token    openssl rand -hex 24
  gen_secret gitea-jwt-secret       sh -c "openssl rand -base64 32 | tr '+/' '-_' | tr -d '='"
  gen_secret gitea-lfs-jwt-secret   sh -c "openssl rand -base64 32 | tr '+/' '-_' | tr -d '='"
  gen_secret gitea-admin-password   openssl rand -hex 12
  gen_secret grafana-admin-password openssl rand -hex 12

  if [ ! -s "${SECRETS_DIR}/ca.crt" ]; then
    (
      cd "$SECRETS_DIR"
      printf '[req]\ndistinguished_name=dn\n[dn]\n[v3_ca]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n' > ca.cnf
      openssl genrsa -out ca.key 2048 2>/dev/null
      openssl req -x509 -new -key ca.key -sha256 -days 825 -subj "/CN=Gitea Lab Local CA" \
        -config ca.cnf -extensions v3_ca -out ca.crt
      printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:git.local,DNS:grafana.local\n' > tls.ext
      openssl genrsa -out tls.key 2048 2>/dev/null
      openssl req -new -key tls.key -subj "/CN=git.local" -out tls.csr
      openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 825 -sha256 \
        -extfile tls.ext -out tls.crt 2>/dev/null
      rm -f tls.csr ca.srl
    )
  fi
  if [ ! -s "${SECRETS_DIR}/default-server.crt" ]; then
    # Served for hosts that match no Ingress; deliberately NOT signed by the lab CA.
    openssl req -x509 -newkey rsa:2048 -nodes -days 825 -subj "/CN=default.invalid" \
      -keyout "${SECRETS_DIR}/default-server.key" -out "${SECRETS_DIR}/default-server.crt" 2>/dev/null
  fi
  info "local CA: ${SECRETS_DIR}/ca.crt (import it into your browser to trust https://git.local)"
}

apply_secret() {   # apply_secret <namespace> <kubectl create secret args...>
  local ns="$1"; shift
  kc -n "$ns" create secret "$@" --dry-run=client -o yaml | kc apply -f - >/dev/null
}

install_platform() {
  log "metrics-server"
  helm --kube-context "$CONTEXT" upgrade --install metrics-server metrics-server/metrics-server \
    -n kube-system --version "$METRICS_SERVER_CHART_VERSION" \
    -f platform/metrics-server-values.yaml --wait --timeout 5m \
    || warn "metrics-server did not become ready"

  log "NGINX ingress controller"
  kc create namespace ingress --dry-run=client -o yaml | kc apply -f - >/dev/null
  apply_secret ingress tls default-server-tls \
    --cert="${SECRETS_DIR}/default-server.crt" --key="${SECRETS_DIR}/default-server.key"
  helm --kube-context "$CONTEXT" upgrade --install nginx-ingress \
    oci://ghcr.io/nginx/charts/nginx-ingress --version "$NGINX_INGRESS_CHART_VERSION" \
    -n ingress -f platform/nginx-ingress-values.yaml --wait --timeout 5m \
    || warn "NGINX ingress controller did not become ready"

  log "Monitoring stack (Prometheus, Alertmanager, Grafana)"
  kc create namespace monitoring --dry-run=client -o yaml | kc apply -f - >/dev/null
  apply_secret monitoring tls grafana-tls \
    --cert="${SECRETS_DIR}/tls.crt" --key="${SECRETS_DIR}/tls.key"
  helm --kube-context "$CONTEXT" upgrade --install kube-prometheus-stack \
    prometheus-community/kube-prometheus-stack -n monitoring \
    --version "$KUBE_PROMETHEUS_STACK_CHART_VERSION" \
    -f platform/kube-prometheus-stack-values.yaml \
    --set grafana.adminPassword="$(cat "${SECRETS_DIR}/grafana-admin-password")" \
    --wait --timeout 10m \
    || warn "monitoring stack did not become ready"
}

install_app() {
  log "Gitea application"
  kc apply -f apps/gitea/namespace.yaml
  apply_secret gitea generic postgres-auth \
    --from-file=password="${SECRETS_DIR}/postgres-password"
  apply_secret gitea generic gitea-secrets \
    --from-file=secret-key="${SECRETS_DIR}/gitea-secret-key" \
    --from-file=internal-token="${SECRETS_DIR}/gitea-internal-token" \
    --from-file=metrics-token="${SECRETS_DIR}/gitea-metrics-token" \
    --from-file=jwt-secret="${SECRETS_DIR}/gitea-jwt-secret" \
    --from-file=lfs-jwt-secret="${SECRETS_DIR}/gitea-lfs-jwt-secret"
  apply_secret gitea tls git-local-tls \
    --cert="${SECRETS_DIR}/tls.crt" --key="${SECRETS_DIR}/tls.key"

  kc apply -k security/          || warn "some security objects failed to apply"
  kc apply -k apps/gitea/        || warn "some application objects failed to apply"
  kc apply -k observability/     || warn "some observability objects failed to apply"

  info "waiting for PostgreSQL (up to 5 minutes)"
  kc -n gitea rollout status statefulset/postgres --timeout=300s \
    || warn "PostgreSQL is not ready"
  info "waiting for Gitea (up to 7 minutes)"
  if kc -n gitea rollout status deployment/gitea --timeout=420s; then
    create_admin
    info "running a first database backup"
    kc -n gitea create job --from=cronjob/gitea-db-backup "backup-initial-$(date +%s)" >/dev/null \
      || warn "could not start the first backup job"
  else
    warn "Gitea is not ready"
  fi
}

create_admin() {
  local out
  if out="$(kc -n gitea exec deploy/gitea -c gitea -- gitea admin user create \
        --admin --username gitea-admin --email admin@git.local \
        --password "$(cat "${SECRETS_DIR}/gitea-admin-password")" \
        --must-change-password=false 2>&1)"; then
    info "admin user 'gitea-admin' created"
  elif grep -qi "already exists" <<< "$out"; then
    info "admin user 'gitea-admin' already exists"
  else
    warn "could not create the admin user: $out"
  fi
}

summary() {
  log "Done"
  cat <<EOF
    Add this line to your hosts file (Linux/macOS: /etc/hosts,
    Windows: C:\\Windows\\System32\\drivers\\etc\\hosts):

        127.0.0.1 git.local grafana.local

    Gitea      https://git.local          user: gitea-admin  password: ${SECRETS_DIR}/gitea-admin-password
    Git SSH    ssh://git@git.local:2222/<owner>/<repo>.git
    Grafana    https://grafana.local      user: admin        password: ${SECRETS_DIR}/grafana-admin-password
    Local CA   ${SECRETS_DIR}/ca.crt

    Next: ./verify.sh
EOF
}

status() {
  kc get nodes -o wide
  echo
  kc get pods -A -o wide
}

case "${1:-}" in
  up)
    check_tools
    create_cluster
    install_calico
    prepare_nodes
    helm_repos
    generate_secrets
    install_platform
    install_app
    summary
    ;;
  status) status ;;
  down)   kind delete cluster --name "$CLUSTER" ;;
  purge)  kind delete cluster --name "$CLUSTER"; rm -rf "$SECRETS_DIR" ;;
  *)
    echo "usage: $0 {up|status|down|purge}"
    exit 1
    ;;
esac
