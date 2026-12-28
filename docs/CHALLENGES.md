# Build challenges

Seven pieces of the platform were never built. Each one has a specification and a check in `./verify.sh challenges`. Build them after the platform checks pass: several depend on a healthy platform.

## M1 — Scrape Gitea metrics

Gitea exposes Prometheus metrics at `/metrics` on its HTTP port, protected by a bearer token (already in the `gitea-secrets` Secret, key `metrics-token`).

- Write `observability/gitea-servicemonitor.yaml`: select the `gitea-http` Service, port `http`, path `/metrics`, sending the token as a Bearer `authorization` credential read from that Secret.
- Add it to `observability/kustomization.yaml`.
- Done when: `up{namespace="gitea",service="gitea-http"}` is `1` in Prometheus (check **M1**).

Expect it not to work on the first try. Prometheus runs in another namespace, and this namespace denies traffic by default.

## M2 — Alerts

Write `observability/alert-rules.yaml` with a `PrometheusRule` holding these three alerts:

| Alert | Fires when | For | Severity |
| --- | --- | --- | --- |
| `GiteaDown` | Gitea's scrape target is down or absent | 2m | critical |
| `PostgresDown` | `pg_up` is 0 or the exporter target is down | 2m | critical |
| `GiteaBackupFailed` | a Job created by `gitea-db-backup` has failed (use `kube_job_status_failed` and `kube_job_owner` from kube-state-metrics) | 0m | warning |

Fire each alert once on purpose and screenshot it in Prometheus' Alerts page. Explain in your ADR how you triggered each one without breaking anything permanently.

## M3 — Admission policy

Write a `ValidatingAdmissionPolicy` and a `ValidatingAdmissionPolicyBinding` in `security/admission/`, and add them to `security/kustomization.yaml`. Applies to `Deployments`, `StatefulSets`, `Jobs` and `CronJobs` (create and update) in namespaces labelled `lab.platform/policy=strict`. It must reject:

1. a container or init container image with no tag;
2. a container or init container image with the tag `latest`;
3. a container without `resources.limits.memory`.

Remember the pod template lives at a different path in a CronJob. Every manifest in this repo must still apply after the policy is in place (check **M3a–M3d**).

## M4 — Repository backup

`gitea-db-backup` saves the database, but repositories live on the `gitea-data` volume. Write a CronJob `gitea-repo-backup` (daily, `concurrencyPolicy: Forbid`) whose pods carry the label `app.kubernetes.io/name: gitea-repo-backup` and write a dated `.tar.gz` of the repositories to the `gitea-backups` volume.

Things to work out yourself: both volumes are `ReadWriteOnce`; the repositories are written by user 1000; the namespace enforces Pod Security `restricted`. Trigger it once with `kubectl create job --from=cronjob/gitea-repo-backup` (check **M4**). In `docs/runbooks/restore.md`, write and test the full restore: database and repositories, into a fresh cluster.

## M5 — Right-size Gitea with VPA

1. Install the Vertical Pod Autoscaler from the `kubernetes/autoscaler` repository (pinned release tag; record it in `VERSIONS.env`).
2. Create a `VerticalPodAutoscaler` named `gitea` with `updateMode: "Off"` (check **M5**).
3. Generate load (browse, push repositories, use the API) for 15 minutes, read the recommendation, and update Gitea's requests in Git.
4. ADR: why Gitea runs one replica with `strategy: Recreate`, why there is no HPA, and what would have to change to run two replicas.

## M6 — A real developer account

Create user `dev-riya` in group `gitea-devs` with a client certificate issued through the Kubernetes `CertificateSigningRequest` API (signer `kubernetes.io/kube-apiserver-client`). Write the kubeconfig to `.secrets/dev-riya.kubeconfig` and script the steps in `scripts/create-dev-user.sh`. With it, `kubectl -n gitea get pods` works and `kubectl -n gitea get secrets` is forbidden (check **M6**).

## M7 — Documentation

- `docs/incidents/`: one report per ticket in [TICKETS.md](../TICKETS.md), using `docs/incidents/TEMPLATE.md`.
- `docs/adr/`: at least 3 decision records using `docs/adr/TEMPLATE.md`. Required topics: why PostgreSQL has a dedicated, tainted node; why Gitea's liveness probe does not call `/api/healthz`; your M3 policy design.
- Update the architecture diagram in `README.md` if you change the design.
