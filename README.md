# Gitea on Kubernetes

A self-hosted Git platform (Gitea + PostgreSQL) running on a 3-node Kubernetes cluster on a laptop, built the way a platform team runs production: the F5 NGINX Ingress Controller with TLS, Git over SSH, a dedicated database node, backups, Pod Security, NetworkPolicies, RBAC, quotas, admission control, and Prometheus monitoring.

## The situation

You have inherited this platform from an engineer who left in a hurry. The manifests look complete, but the on-call queue says otherwise: **[TICKETS.md](TICKETS.md)** lists the incidents users have reported. Some faults stop the platform from starting; others only show up under specific conditions.

Your job:

1. **Bring it up** and get every platform check in `./verify.sh` to pass by finding and fixing the faults. For every fault, write an incident report in `docs/incidents/`.
2. **Finish the platform**: the previous engineer left 7 pieces unbuilt. They are specified in [docs/CHALLENGES.md](docs/CHALLENGES.md).
3. **Explain your decisions** in `docs/adr/`.

Read [docs/DEBUGGING.md](docs/DEBUGGING.md) before you start. It is the method, not the answers.

## Architecture

```text
 laptop :443/:80/:2222
        |
 [kind control-plane]  NodePorts 30443 / 30080 / 30022
        |
 NGINX Ingress x2 (ns ingress, one per node) - HTTPS -> gitea-http:3000 --+
        |                                                                  |
        +------------------------------ TCP ssh ----> gitea-ssh:2222 ----> Gitea (ns gitea, tier=app node)
                                                                           |  5432
 Prometheus / Grafana (ns monitoring) --9187--> postgres_exporter          v
                                                 PostgreSQL StatefulSet (tier=data node, tainted)
                                                           ^  5432
                                                 gitea-db-backup CronJob (pg_dump -> PVC)
```

| Node | Label / taint | Runs |
| --- | --- | --- |
| `gitea-lab-control-plane` | control plane | API server, etcd, scheduler, controller manager |
| `gitea-lab-worker` | `tier=app` | Gitea, NGINX Ingress Controller, monitoring |
| `gitea-lab-worker2` | `tier=data`, taint `dedicated=data:NoSchedule` | PostgreSQL, NGINX Ingress Controller |

## If you learned the community ingress-nginx

The community `ingress-nginx` controller was retired in March 2026 and no longer receives security fixes, so this platform runs the **F5 NGINX Ingress Controller**: the same NGINX underneath and the same `Ingress` objects, with a few differences.

| Task | Community ingress-nginx | This platform (F5 NGINX Ingress Controller) |
| --- | --- | --- |
| Ingress class | `ingressClassName: nginx` | `ingressClassName: nginx` (same) |
| Annotations | `nginx.ingress.kubernetes.io/...` | `nginx.org/...` |
| Upload size | `nginx.ingress.kubernetes.io/proxy-body-size` | `nginx.org/client-max-body-size` |
| HTTP to HTTPS redirect | on by default when the Ingress has `tls` | on by default when the Ingress has `tls` (`nginx.org/ssl-redirect`) |
| Raw TCP (Git over SSH) | `tcp-services` ConfigMap | a `GlobalConfiguration` listener + a `TransportServer` object |
| Custom NGINX snippets | `configuration-snippet` annotations | disabled (they were a major source of ingress-nginx vulnerabilities) |
| Controller pods | `ingress-nginx-controller` | `deploy/nginx-ingress-controller` in namespace `ingress` |
| See the generated config | `kubectl exec ... -- cat /etc/nginx/nginx.conf` | `kubectl -n ingress exec deploy/nginx-ingress-controller -- nginx -T` |

## Quick start

**Prerequisites** (8 GB RAM, 4 CPU threads, 20 GB free disk):

| OS | Install | Run commands from |
| --- | --- | --- |
| macOS | Docker Desktop (give it 6 GB RAM), then `brew install kind kubectl helm` | Terminal |
| Linux | Docker Engine, then kind, kubectl and helm binaries | Terminal |
| Windows 10/11 | Docker Desktop with the WSL 2 backend, Ubuntu from the Microsoft Store, then kind, kubectl and helm Linux binaries inside Ubuntu | WSL Ubuntu shell |

```bash
./bootstrap.sh up        # 10-15 minutes the first time
./verify.sh              # what works and what does not
```

Add `127.0.0.1 git.local grafana.local` to your hosts file (Windows: `C:\Windows\System32\drivers\etc\hosts`), then open https://git.local. Passwords are in `.secrets/`, which is git-ignored.

`bootstrap.sh up` is safe to run again after every fix. `./bootstrap.sh down` deletes the cluster; `purge` also deletes `.secrets/`.

## Rules

- Fix faults in the files, commit, and re-apply. A fix that exists only in the live cluster (`kubectl edit`, `kubectl patch`) does not count.
- One commit per fault, with the ticket number in the message: `fix(T03): ...`.
- Do not delete a check, a policy or a resource to make a symptom go away. Removing the NetworkPolicies makes P5 pass and fails the review.
- Your repository is unique: the faults in it are not the same as your classmates'. Comparing notes on method is fine; copying fixes will not work.

## Repository layout

```text
bootstrap.sh            one-command setup
verify.sh               platform and challenge checks
VERSIONS.env            every pinned version
cluster/                kind cluster definition
platform/               Helm values: NGINX Ingress Controller, metrics-server, kube-prometheus-stack
apps/gitea/             namespace, PostgreSQL, Gitea, ingress, backups (kustomize)
security/               quota, NetworkPolicies, RBAC, admission (M3)
observability/          ServiceMonitors and alert rules
docs/                   CHALLENGES, DEBUGGING, adr/, incidents/
TICKETS.md              reported incidents
```
