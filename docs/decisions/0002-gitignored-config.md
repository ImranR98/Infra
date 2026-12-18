# 0002 — Gitignored configuration and secrets

## Decision

Real deployment values and secrets remain in gitignored `config/` and
`targets/*/compose/.env`. New secrets are rendered into Kubernetes Secrets by
outer Helm charts from those values, never placed in HelmChart
`valuesContent`. Encrypted secrets in Git are not used.

Optional feature blocks that require new secrets (currently `backup:`) stay
commented in `targets/srv0/config_template/values.yaml` and disabled by chart
defaults until populated.

## Why

The operator explicitly rejected adding an encrypted-secrets workflow for now.
Keeping the existing split avoids a second source of truth and a new key
management process.

## Revisit trigger

Multiple deployers need shared encrypted values, or secret rotation must be
auditable from Git. SOPS/age with passphrase-only operation can be evaluated
then.
