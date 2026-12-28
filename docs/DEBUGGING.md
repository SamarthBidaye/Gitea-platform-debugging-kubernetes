# How to debug this platform

Work from the outside in, one layer at a time, and write down what you observed before you change anything. Each layer below has the question to answer and the commands that answer it.

## 0. Start every session the same way

```bash
./verify.sh platform                 # which symptoms exist right now
kubectl get pods -A -o wide          # anything not Running/Ready, and on which node
kubectl -n gitea get events --sort-by=.lastTimestamp | tail -30
```

Pick the **first** failing layer below and stay there until it is fixed. A broken database makes every layer above it look broken.

## 1. Scheduling — is the pod placed on a node?

Symptom: `Pending`.

```bash
kubectl -n gitea describe pod <pod>          # read the Events section, last lines first
kubectl get nodes --show-labels
kubectl describe node <node> | grep -A3 Taints
kubectl -n gitea get pvc                       # a Pending PVC keeps its pod Pending
kubectl -n gitea describe resourcequota,limitrange
```

Questions: does any node match the pod's affinity? Does the pod tolerate that node's taints? Does the namespace quota allow it? Is its volume bound?

If the pod does not exist at all, the controller could not create it: look at the ReplicaSet or StatefulSet events (`kubectl -n gitea describe rs` / `describe sts`). Admission (Pod Security, quota, LimitRange) rejects pods there.

## 2. Startup — does the container start?

Symptoms: `CreateContainerConfigError`, `Init:0/1`, `CrashLoopBackOff`, `OOMKilled`.

```bash
kubectl -n gitea describe pod <pod>                    # Last State, Reason, Exit Code
kubectl -n gitea logs <pod> -c <container>             # current run
kubectl -n gitea logs <pod> -c <container> --previous  # the run that crashed
kubectl -n gitea get secret <name> -o jsonpath='{.data}' | head   # keys only matter here
```

Exit code 137 with reason `OOMKilled` is memory. `CreateContainerConfigError` is almost always a missing ConfigMap, Secret or key. An init container that never finishes is waiting for something it cannot reach.

## 3. Readiness — is the container accepted for traffic?

Symptom: `Running` but `0/1 Ready`, or restarts increasing.

```bash
kubectl -n gitea describe pod <pod> | grep -A5 -E 'Liveness|Readiness|Startup'
kubectl -n gitea get events --field-selector involvedObject.name=<pod>
kubectl -n gitea port-forward deploy/gitea 3000:3000   # then curl the probe path yourself
```

A probe is an HTTP request or command the kubelet runs. Run the same request yourself and compare.

## 4. Service — does the Service find the pods?

Symptom: the ingress returns 502/503/504, or another pod cannot connect.

```bash
kubectl -n gitea get svc,endpointslices
kubectl -n gitea get pods --show-labels
kubectl -n gitea get svc <svc> -o yaml       # selector, port, targetPort
```

No endpoints means the selector matches no Ready pod. Endpoints present but connection refused means the target port is wrong.

## 5. Network — is traffic allowed?

Symptom: timeouts (not "connection refused") between pods, or DNS lookups failing.

```bash
kubectl -n gitea get networkpolicy
kubectl -n gitea describe networkpolicy <name>
kubectl get ns --show-labels
kubectl -n kube-system get pods --show-labels | grep -i dns
```

Test from a pod with the same labels as the real client. Copy the `probe` function from `verify.sh`: it starts a throw-away busybox pod that passes Pod Security `restricted`. Remember: a connection is allowed only if the source's egress **and** the destination's ingress both allow it.

## 6. Ingress — does NGINX route to the Service?

Symptoms: an NGINX error page (404, 502, 504), the wrong certificate or a failed TLS handshake, SSH refused.

```bash
kubectl -n gitea get ingress,transportserver
kubectl -n gitea describe ingress gitea                # Events: AddedOrUpdated, or Warning/Rejected and why
kubectl -n gitea describe transportserver gitea-ssh
kubectl -n ingress logs deploy/nginx-ingress-controller | tail -50
kubectl -n ingress get svc -o wide                     # NodePorts
kubectl -n ingress get globalconfiguration -o yaml     # the ssh listener
docker port gitea-lab-control-plane                    # laptop port -> node port mapping
curl -vk --resolve git.local:443:127.0.0.1 https://git.local/ 2>&1 | grep -E 'subject|HTTP/|alert'
# the config NGINX actually generated:
kubectl -n ingress exec deploy/nginx-ingress-controller -- nginx -T 2>/dev/null | grep -A20 'server_name git.local'
```

A 404 page from nginx means no Ingress matched the host or path (you are on the default server, whose certificate is `CN=default.invalid`). 502 means NGINX found the Ingress but could not get a response from any endpoint. 504 means it waited for the upstream and gave up. A TLS handshake that fails outright usually means the Ingress's TLS Secret is missing or invalid.

## 7. Application — is the app itself healthy?

```bash
kubectl -n gitea logs deploy/gitea -c gitea | grep -iE 'error|fatal|panic' | tail
kubectl -n gitea exec deploy/gitea -c gitea -- cat /etc/gitea/app.ini   # rendered config
kubectl -n gitea exec postgres-0 -c postgres -- psql -U gitea -c '\dt' | head
```

## 8. Faults that only appear under conditions

Some tickets describe behaviour, not a broken state: something that happens during a restart, at a scheduled time, or for one kind of user. Reproduce the condition on purpose (delete a pod, trigger a CronJob by hand, impersonate a user with `--as`/`--as-group`) and watch what happens. `kubectl get pods -w` and `kubectl get events -w` in a second terminal are your friends.

## Writing it down

Fill in `docs/incidents/TEMPLATE.md` for every ticket while you work, not afterwards. The diagnosis section is graded on the commands you ran and what each one told you, not only on the fix.
