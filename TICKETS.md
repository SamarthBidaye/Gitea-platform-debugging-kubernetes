# Open incident tickets

Users and auditors have reported 8 problems with this platform.
Each ticket has exactly one root cause somewhere in this repository. Several faults can
produce overlapping symptoms, so fix the lowest layer first (see docs/DEBUGGING.md) and
re-run `./verify.sh` after every fix. Some tickets describe behaviour that only appears
under certain conditions; `verify.sh` cannot catch those, so reproduce them yourself.

Write one report per ticket in `docs/incidents/` and reference the ticket number in your
fix commit. Hints are in `hints/`: use them only when stuck, and record in each report
how many you used (each hint used reduces that ticket's marks).

| Ticket | Report |
| --- | --- |
| T01 | PostgreSQL crashes on first start (CrashLoopBackOff) and never initialises the database. |
| T02 | Gitea passes its init step and then crashes in a loop. The last log lines mention the database. |
| T03 | The backup job fails with 'could not translate host name'. Gitea, which uses the same database, works. |
| T04 | Only one ingress controller pod is running; the second has been Pending since install. The site works, but losing one node would take it down. |
| T05 | PostgreSQL is Ready, but nothing can resolve the name 'postgres': Gitea waits at Init, backups fail, and the database disappeared from Prometheus. |
| T06 | The Gitea pod restarts again and again (CrashLoopBackOff). Each run's log ends normally while Gitea is still starting up, with no error. |
| T07 | Developers in the gitea-devs group get 'Forbidden' when they run kubectl logs in the gitea namespace, although they can list pods. |
| T08 | https://git.local returns 'Bad Gateway'. The Service has endpoints and the pod is Ready. |
