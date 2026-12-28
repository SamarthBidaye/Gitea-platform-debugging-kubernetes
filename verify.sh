#!/usr/bin/env bash
# Health and acceptance checks for the Gitea platform.
# It tells you WHAT is failing, never WHY. Finding the why is the job.
#
#   ./verify.sh            run every check
#   ./verify.sh platform   only the platform checks (P*)
#   ./verify.sh challenges only the build challenges (M*)
#
# Passing every check does not prove the platform is fault-free:
# some reported incidents can only be confirmed by reading and testing.
set -u   # no pipefail: checks pipe into grep -q on purpose

cd "$(dirname "$0")" || exit 1
# shellcheck source=VERSIONS.env
source ./VERSIONS.env

CONTEXT="kind-gitea-lab"
SECRETS_DIR=".secrets"
PASS=0; FAIL=0
kc() { kubectl --context "$CONTEXT" "$@"; }

check() {   # check <id> <description> <command...>
  local id="$1" desc="$2"; shift 2
  if "$@" >/dev/null 2>&1; then
    printf '  \033[32mPASS\033[0m  %-4s %s\n' "$id" "$desc"; PASS=$((PASS+1))
  else
    printf '  \033[31mFAIL\033[0m  %-4s %s\n' "$id" "$desc"; FAIL=$((FAIL+1))
  fi
}

# curl against the ingress without needing the hosts file
gcurl() { curl -sS --max-time 10 --cacert "${SECRETS_DIR}/ca.crt" \
  --resolve git.local:443:127.0.0.1 --resolve git.local:80:127.0.0.1 "$@"; }
admin_pw() { cat "${SECRETS_DIR}/gitea-admin-password"; }

prom_query() {   # prom_query <url-encoded PromQL>
  kc get --raw "/api/v1/namespaces/monitoring/services/prometheus-operated:web/proxy/api/v1/query?query=$1"
}

# Run a throw-away busybox pod in the gitea namespace and return its exit code.
probe() {   # probe <label app.kubernetes.io/name> <shell command>
  local name="probe-$RANDOM"
  kc -n gitea run "$name" --rm -i --quiet --restart=Never --image="$BUSYBOX_IMAGE" \
    --labels="app.kubernetes.io/name=$1" --pod-running-timeout=60s \
    --overrides="{\"spec\":{\"securityContext\":{\"runAsNonRoot\":true,\"runAsUser\":65534,\"seccompProfile\":{\"type\":\"RuntimeDefault\"}},\"containers\":[{\"name\":\"$name\",\"image\":\"$BUSYBOX_IMAGE\",\"command\":[\"sh\",\"-c\",\"$2\"],\"securityContext\":{\"allowPrivilegeEscalation\":false,\"capabilities\":{\"drop\":[\"ALL\"]}},\"resources\":{\"requests\":{\"cpu\":\"10m\",\"memory\":\"16Mi\"},\"limits\":{\"cpu\":\"100m\",\"memory\":\"32Mi\"}}}]}}"
}

# ---------------------------------------------------------------- platform checks
nodes_ready() { [ "$(kc get nodes --no-headers | grep -c ' Ready ')" -eq 3 ]; }
ingress_spread() {
  local nodes
  nodes="$(kc -n ingress get pods -l app.kubernetes.io/name=nginx-ingress --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | grep -c .)"
  [ "$nodes" -ge 2 ]
}
pod_ready() {   # pod_ready <label value>
  kc -n gitea get pods -l "app.kubernetes.io/name=$1" \
    -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -q True
}
postgres_on_data_node() {
  local node
  node="$(kc -n gitea get pod postgres-0 -o jsonpath='{.spec.nodeName}')"
  [ -n "$node" ] && [ "$(kc get node "$node" -o jsonpath='{.metadata.labels.tier}')" = "data" ]
}
https_ok()      { [ "$(gcurl -o /dev/null -w '%{http_code}' https://git.local/api/healthz)" = "200" ]; }
http_redirect() { gcurl -o /dev/null -w '%{http_code} %{redirect_url}' http://git.local/ | grep -Eq '^30[18] https://git.local'; }
ssh_open()      { ssh-keyscan -T 5 -p 2222 127.0.0.1 2>/dev/null | grep -q 'ssh-'; }
api_write() {
  local repo="verify-$RANDOM" code
  code="$(gcurl -o /dev/null -w '%{http_code}' -u "gitea-admin:$(admin_pw)" \
    -H 'Content-Type: application/json' -d "{\"name\":\"$repo\",\"auto_init\":true}" \
    https://git.local/api/v1/user/repos)"
  gcurl -o /dev/null -u "gitea-admin:$(admin_pw)" -X DELETE "https://git.local/api/v1/repos/gitea-admin/$repo"
  [ "$code" = "201" ]
}
backup_ran() {
  kc -n gitea get pods -l app.kubernetes.io/name=gitea-backup --field-selector=status.phase=Succeeded \
    --no-headers | grep -q .
}
dns_works()        { probe np-probe "nslookup postgres.gitea.svc.cluster.local"; }
db_isolated()      { ! probe np-probe "nc -z -w 3 postgres 5432"; }
no_internet()      { ! probe np-probe "nc -z -w 3 1.1.1.1 443"; }
dev_can_read()     { [ "$(kc auth can-i get pods --subresource=log -n gitea --as=dev --as-group=gitea-devs)" = "yes" ]; }
dev_no_secrets()   { [ "$(kc auth can-i get secrets -n gitea --as=dev --as-group=gitea-devs)" = "no" ]; }
psa_enforced()     { [ "$(kc get ns gitea -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" = "restricted" ]; }
postgres_scraped() { prom_query 'up%7Bnamespace%3D%22gitea%22%2Cservice%3D%22postgres%22%7D' | grep -q '"1"\]'; }

# ---------------------------------------------------------------- challenge checks
gitea_scraped() { prom_query 'up%7Bnamespace%3D%22gitea%22%2Cservice%3D%22gitea-http%22%7D' | grep -q '"1"\]'; }
rules_loaded() {
  local rules
  rules="$(kc get --raw /api/v1/namespaces/monitoring/services/prometheus-operated:web/proxy/api/v1/rules)"
  for r in GiteaDown PostgresDown GiteaBackupFailed; do
    printf '%s' "$rules" | grep -q "\"name\":\"$r\"" || return 1
  done
}
policy_rejects() {   # policy_rejects <image> <with memory limit: yes|no>
  local res='{}'
  [ "$2" = "yes" ] && res='{"limits":{"memory":"64Mi","cpu":"100m"},"requests":{"memory":"16Mi","cpu":"10m"}}'
  local out
  out="$(cat <<EOF | kc apply --dry-run=server -f - 2>&1
apiVersion: apps/v1
kind: Deployment
metadata: {name: policy-probe, namespace: gitea}
spec:
  replicas: 1
  selector: {matchLabels: {app: policy-probe}}
  template:
    metadata: {labels: {app: policy-probe}}
    spec:
      containers: [{name: c, image: "$1", resources: $res}]
EOF
)"
  printf '%s' "$out" | grep -qi 'ValidatingAdmissionPolicy'
}
policy_latest()   { policy_rejects nginx:latest yes; }
policy_untagged() { policy_rejects nginx yes; }
policy_limits()   { policy_rejects nginx:1.27.3 no; }
policy_allows()   { ! policy_rejects nginx:1.27.3 yes; }
repo_backup_ran() {
  kc -n gitea get cronjob gitea-repo-backup && \
  kc -n gitea get pods -l app.kubernetes.io/name=gitea-repo-backup --field-selector=status.phase=Succeeded \
    --no-headers | grep -q .
}
vpa_exists() { kc -n gitea get verticalpodautoscalers.autoscaling.k8s.io gitea; }
dev_user() {
  local kcfg="${SECRETS_DIR}/dev-riya.kubeconfig"
  [ -s "$kcfg" ] || return 1
  kubectl --kubeconfig "$kcfg" auth whoami -o jsonpath='{.status.userInfo.groups}' | grep -q gitea-devs &&
  kubectl --kubeconfig "$kcfg" -n gitea get pods &&
  ! kubectl --kubeconfig "$kcfg" -n gitea get secrets
}
docs_written() {
  [ "$(find docs/adr -name '*.md' ! -name 'TEMPLATE.md' 2>/dev/null | grep -c .)" -ge 3 ] &&
  [ "$(find docs/incidents -name '*.md' ! -name 'TEMPLATE.md' 2>/dev/null | grep -c .)" -ge 1 ]
}

run_platform() {
  echo; echo "Platform"
  check P1  "3 nodes Ready"                                   nodes_ready
  check P2  "Ingress controller spread across 2 nodes"        ingress_spread
  check P3  "PostgreSQL Ready"                                pod_ready postgres
  check P4  "PostgreSQL runs on the data node"                postgres_on_data_node
  check P5  "Gitea Ready"                                     pod_ready gitea
  check P6  "https://git.local/api/healthz returns 200 with a trusted certificate" https_ok
  check P7  "http://git.local redirects to https"             http_redirect
  check P8  "Git SSH answers on port 2222"                    ssh_open
  check P9  "Admin can create a repository through the API"   api_write
  check P10 "At least one database backup succeeded"          backup_ran
  check P11 "Pods in gitea can resolve cluster DNS"           dns_works
  check P12 "Unlisted pods cannot reach PostgreSQL"           db_isolated
  check P13 "Pods in gitea cannot reach the internet"         no_internet
  check P14 "Developers can read pod logs in gitea"           dev_can_read
  check P15 "Developers cannot read Secrets"                  dev_no_secrets
  check P16 "Namespace enforces Pod Security 'restricted'"    psa_enforced
  check P17 "Prometheus scrapes PostgreSQL"                   postgres_scraped
}

run_challenges() {
  echo; echo "Build challenges (docs/CHALLENGES.md)"
  check M1  "Prometheus scrapes Gitea"                         gitea_scraped
  check M2  "Alert rules GiteaDown, PostgresDown, GiteaBackupFailed loaded" rules_loaded
  check M3a "Admission policy rejects :latest images"          policy_latest
  check M3b "Admission policy rejects untagged images"         policy_untagged
  check M3c "Admission policy rejects containers without a memory limit" policy_limits
  check M3d "Admission policy allows a compliant Deployment"   policy_allows
  check M4  "Repository backup CronJob exists and has succeeded" repo_backup_ran
  check M5  "VPA recommends resources for Gitea"               vpa_exists
  check M6  "dev-riya kubeconfig works with read-only access"  dev_user
  check M7  "Design decisions and incident reports written"    docs_written
}

[ -s "${SECRETS_DIR}/ca.crt" ] || { echo "No ${SECRETS_DIR}/ - run ./bootstrap.sh up first"; exit 1; }
case "${1:-all}" in
  platform)   run_platform ;;
  challenges) run_challenges ;;
  *)          run_platform; run_challenges ;;
esac
echo; echo "  ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
