# Deploy & verify

## Preconditions

- `master` pushed; `bash scripts/validate.sh <target>` clean for every target being deployed.
- The Infra PR being deployed is approved and merged locally. The scheduled
  Renovate runner does not merge Infra PRs. Updates open as soon as their
  registry or chart publishes them; a missing update means the run has not
  happened yet, not that a hold is pending.
- srv0: an unlock session is active (`bash scripts/kubeconfig-unlock.sh` holds the ACL
  until Ctrl-C). The admin kubeconfig is root-only; without the unlock, `kubectl` and
  `helm` fail with permission denied.
- Check for dirty files before helm: `helm upgrade` renders the working tree, so
  uncommitted changes would deploy too.
- Remote machines deploy from their own checkout; they must `git pull` first.

## App image → Infra PR ordering

The app image and its Infra pin are two automatic steps:

1. Renovate auto-merges the app PR (or the skill merges a ready exception).
   Record the merge commit SHA. Do not merge while `renovate/stability-days` is
   pending.
2. The app's default-branch `publish` job pushes and verifies `:sha-<commit>`
   and promotes `:latest`. Workflow-only merges are path-ignored and change no
   image.
3. The next scheduled Renovate run opens/refreshes the first-party Infra
   `docker-digests` PR (and any other published update). If a pin has not
   appeared, the publish is still running/failed or the next run is pending; run
   `bash scripts/renovate.sh infra` to refresh on demand. Never edit the digest
   by hand.
4. Validate the Infra PR, get approval, merge/push, then deploy.

## Tooling pins (`scripts/prereqs.sh`)

`HELM_VERSION` in `scripts/prereqs.sh` is machine-local tooling, not a cluster or
app release. After merging a bump, run `bash scripts/prereqs.sh` on srv0 and
vps0 (over SSH; root can run it directly) and print the command for
pc/bigpc/rpi; if sudo needs a password, put it in the pending commands instead.
The script upgrades a helm whose version differs from the pin,
including a writable user-local helm that shadows `/usr/local/bin`. Confirm
`helm version --short` matches on each host, and report any host left on the old
version.

## Compose image cleanup (after `up -d`)

Every compose deploy that replaces an image leaves the old one behind. After the
changed services are verified, reclaim unused images on that host:

```bash
sudo docker image prune -af --filter until=336h
```

- The two-week floor matches `targets/vps0/docker-prune/docker-image-prune.service`
  and keeps recent pinned digests available for quick rollbacks.
- Run it yourself only when `sudo -n true` succeeds on the target (vps0 is
  normally root over SSH, so it can run there directly). Otherwise print the
  same command for the user.
- Include it in the pending commands for pc/bigpc/rpi, where this agent does not
  deploy.
- Kubernetes deploys need no equivalent — kubelet garbage-collects images.

## srv0 (K3s) — apply base, then apps

Use the K3s deploy block in
[Operations: deploy](../../../../docs/reference/operations.md#deploy). Apply `base` before
`apps`; delete in reverse order if ever needed. Verify with
[Operations: verify](../../../../docs/reference/operations.md#verify).

## srv0 compose sidecars

The public-exposure client is a host-network compose service, separate from K3s.
Use the srv0 sidecar block in
[Operations: deploy](../../../../docs/reference/operations.md#compose-targets). Docker
requires `sudo`; if the current agent user cannot run it non-interactively,
print the command for the user to run in their shell. After a deploy that
replaced the image, finish with the host image prune from
[Compose image cleanup](#compose-image-cleanup-after-up--d).

## vps0 (Compose over SSH)

Ask the user for the vps0 SSH target (`user@host`) and the repo path there on every
run — never hardcode or assume them. Verify the checkout with `ls -d <repo path>`,
then:

```bash
ssh -A <user@host> 'set -e; cd <repo path> && git pull --ff-only &&
  bash scripts/validate.sh vps0'
```

Then run the vps0 Compose block in
[Operations: deploy](../../../../docs/reference/operations.md#compose-targets). Run
`bash scripts/render-vps0-authelia.sh` first when the Authelia rules changed;
`validate.sh` fails if the rendered config is stale.

Confirm health with the same flags plus `ps <services>`. When the deploy
replaced an image, run the host image prune from
[Compose image cleanup](#compose-image-cleanup-after-up--d) over the same SSH
session (root can run it directly; otherwise check `sudo -n true`). `-A`
(agent forwarding) is only needed so the remote `git pull` can authenticate to
the git host; a deploy key there removes the need for it.

## pc / rpi — print these, do not run

Use the pc/rpi block in
[Operations: deploy](../../../../docs/reference/operations.md#compose-targets). On the
machine: `git pull`, run `validate.sh <target>`, then the Compose block, then
`sudo docker image prune -af --filter until=336h`. `pc` and `rpi` have no
`config_template`, so the machine-fact `.env` (written by `prereqs.sh`) is the
only env file.

## bigpc — print these, do not run

Use the bigpc block in
[Operations: deploy](../../../../docs/reference/operations.md#compose-targets). On the
machine: `git pull`, run `validate.sh bigpc`, then the Compose block, then
`sudo docker image prune -af --filter until=336h`. `bigpc` has a
`config_template` (`SERVICES_DOMAIN` and the D4TA agent file), so it keeps both
env files; the machine-fact `.env` is written by `prereqs.sh`, not by the deploy
command.

## Verification checklist

- `kubectl get pods -A --no-headers | grep -vE 'Running|Completed'` — only pre-existing
  failures remain; investigate anything new before reporting success.
- `kubectl -n apps rollout status deploy/<name> --timeout=120s` for each affected app.
- `kubectl -n base get helmcharts` and `kubectl -n apps get helmcharts` — no FAILED.
- `kubectl get pvc -A --no-headers | grep -v Bound` — no unbound or lost PVCs
  (`nfs-apps` is the default StorageClass; `local-apps` is its local twin).
- `kubectl get --raw /readyz` — `ok`.
- `kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp | tail`
  — no new post-deploy warnings.
- Running images match the merged tags:
  `kubectl -n apps get deploy <name> -o jsonpath='{.spec.template.spec.containers[0].image}'`.
- StatefulSets (for example Open WebUI) are checked with `get statefulset`, not
  `get deploy`.
- Compose: `sudo docker compose ... ps` healthy for every changed service; check
  `docker logs --tail 20 <svc>` on auth/data services for startup errors.
- Compose image cleanup: `sudo docker image prune -af --filter until=336h` ran
  on every reachable compose target that replaced an image (or is recorded in
  the pending commands), and the reclaimed space is noted.
- Public edge: `curl -sS -o /dev/null -w '%{http_code}' https://<host>` for a
  representative app, and a control-plane request through the public-exposure
  tunnel.

## Upgrade-watch playbook (k3s Plan bumps)

1. Apply `srv0-base` with the raw Helm command; both Plans flip to the new version
   and the controller creates `apply-server-plan-*` / `apply-agent-plan-*` jobs
   (concurrency 1, cordon on).
2. Agent-plan waits for server-plan (its `prepare` references it).
3. Watch with `kubectl -n system-upgrade get plans,jobs,pods`. During a node restart
   the original job pod goes `Unknown` and the job controller spawns a replacement —
   expected; the replacement finishes the job.
4. Nodes go `SchedulingDisabled`, then `Ready` at the new version; roughly 4 minutes
   per node.
5. After both Plans report COMPLETE and nodes are Ready/uncordoned, re-run the full
   verification checklist (PVCs, apps, readyz).
6. The srv0 k3s restart clears the kubeconfig ACL — the user must re-run
   `bash scripts/kubeconfig-unlock.sh` afterwards.
7. To keep watching through the API blip, snapshot the unlocked kubeconfig to a 0600
   temp file (`install -m 600 /etc/rancher/k3s/k3s.yaml /tmp/k3s-watch.yaml`, then
   `KUBECONFIG=/tmp/k3s-watch.yaml kubectl ...`) and delete it when done. Never change
   permissions on the real file and never leave a permanent `KUBECONFIG`.

## Troubleshooting

- Plan not progressing: inspect `kubectl -n system-upgrade get plans -o yaml`
  (status/conditions) and `kubectl -n system-upgrade logs job/<job> -c upgrade`. A
  stalled job usually means a node failed to restart k3s — check on the node
  (`systemctl status k3s`, journal) rather than forcing a re-run.
- Pre-existing failures (for example a failed nightly state-backup run) are not caused
  by the deploy — triage them separately and say so explicitly.
- Orphaned `Unknown`/`Error` pods are safe to delete once their owning job is
  Complete/Failed; leave Completed job pods as history.
- A failed app publish is not fixed by deploying Infra. Fix the app CI first, wait
  for the new publish, then pin/refresh Infra.
