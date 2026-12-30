# T01 — <PostgreSQL crash>

**Ticket:** T01
**Status:** Inprogress
**Time to resolve:** <hh:mm>

## Symptom

PostgreSQL crashes on first start (CrashLoopBackOff) and never initialises the database.

## Diagnosis

The commands you ran, in order, and what each one told you. Include dead ends.

```

kubectl get all -n gitea    ( Get all the gitea namespace contents )
kubectl get pods -n gitea

```

## Root cause

One or two sentences: which object, which field, and why it produced the symptom.

## Fix

The change (file and field) and the commit that holds it.

## Prevention

What would have caught this before production: a check, a policy, a review rule, an alert.
