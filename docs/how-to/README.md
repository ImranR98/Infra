# How-to guides

Task recipes for operating and changing the stack. These are not part of the
linear guided tour; use the one that matches what you need to do.

| Task | Page |
|---|---|
| Prepare a machine, create config, first deploy | [First boot](first-boot.md) |
| Deploy `srv0` or Compose targets, verify rollouts | [Deploy and verify](deploy.md) |
| Add an app to the `srv0` stack | [Add an app](add-an-app.md) |
| Publish a new hostname or make a route private | [Publish an app or route](publish-an-app.md) |
| Inspect snapshots, restore data, run a restore drill | [Backup and restore](backup-and-restore.md) |
| Diagnose a problem with read-only commands | [Inspect and troubleshoot](inspect-and-troubleshoot.md) |
| Updates, Renovate, maintenance tasks | [Update and maintain](update-and-maintain.md) |

## Common rules for commands

- Run commands **from the repository root** unless a page says otherwise.
- On hosts that need `kubectl`, unlock kubeconfig in a separate terminal with
  `bash scripts/kubeconfig-unlock.sh` and keep it running; Ctrl-C or `--lock`
  cleans up.
- Replace `<PLACEHOLDER>` values before running a command. Do not paste
  placeholders containing angle brackets directly into shell assignments;
  assigning `VAR=<value>` in shell means redirection.
- Never print Secret bodies or rendered real-config manifests (`kubectl get
  secret -o yaml`, `helm get values`, raw `helm template`). Read-only inspection
  commands below avoid that.
- Use `bash scripts/validate.sh <TARGET>` before deploying. CI validates `srv0`
  and `vps0`; local validation is optional.
- Commands marked **mutating** change live state; read the surrounding text and
  verify the target first.
