# 0005 — Kyverno policy as code

## Decision

Kyverno 1.20 CEL `ValidatingPolicy` resources live in
`targets/srv0/k3s-kyverno` and are enforced in-cluster. The same policies run
through Kyverno CLI during validation and CI. Pod Security Admission remains
the namespace baseline; Kyverno adds app pod-security/resource checks and a
PVC backup-decision audit policy.

Policies roll out in Audit mode before Deny. Validation webhooks use
`failurePolicy: Ignore` so a single-node controller outage cannot block pod
creation; health and policy reports are monitored.

## Why

Policy checks should not be duplicated as bespoke shell loops. One policy
definition tested locally and applied in the cluster is the standard model.

## Revisit trigger

Policy scope expands beyond pod/PVC invariants, or a second cluster requires
central policy distribution.
