---
name: deploy
description: Deploy merged Infra changes from origin/master to reachable homelab targets (srv0 K3s chart and sidecar, vps0 Compose), validate first, verify live state, and hand off exact manual commands for targets without access. Use when asked to deploy latest commits/changes, run a pending deploy, or roll out merged Renovate/digest updates.
---

# Deploy Infra changes

Pull the latest Infra `master`, find what differs from the live targets, validate,
deploy only to targets you actually have access to, verify from live state, and
print exact remaining commands for everything else. Follow
[deploy and verify](../../../docs/how-to/deploy.md), [update and maintain](../../../docs/how-to/update-and-maintain.md),
and [AGENTS.md](../../../AGENTS.md).

Treat an explicit `@deploy` / "deploy latest" request as approval for routine
merged updates present at sync time. Confirm first before special
maintenance-window or destructive changes (K3s/SUC upgrades, Kata installs,
destructive migrations, breaking config changes, forced restarts of a whole
stack). Never print secrets, read `config/` values without section-scoped
consent, or print `helm get values`/manifests/Secret YAML.

## Access and hard rules

- Read `~/.ssh/config` and probe access without prompting (`ssh -o
  BatchMode=yes`). Typical access: `vps0` over SSH (repo `/root/Infra`,
  passwordless sudo) and `srv0Local` over LAN (user `imranr`, canonical
  checkout `~/Main/Infra`, not the stale legacy `~/Infra`).
- Only deploy a target when you have access and the user granted it. Do not
  try to obtain/bypass permissions, guess passwords, or elevate privileges.
  `sudo -n true` tells you whether host Compose/docker apply is possible.
- On srv0, kubeconfig stays root-only; use an already active unlocked
  `~/.kube/config` symlink (from `bash scripts/kubeconfig-unlock.sh` run on
  srv0 in its own session) or ask the user to unlock. Never change permissions,
  copy credentials, or leave a permanent `KUBECONFIG`.
- Remote checkouts keep gitignored `config/` and `targets/*/compose/.env` /
  `compose.private.yaml`. Preserve them and leave unrelated WIP/untracked files
  untouched. If a remote checkout has diverged old history but is clean,
  preserve its old commits with `git branch backup/<name>-<sha> HEAD`, fetch
  latest `master`, and reset/checkout to it (vps0 can fetch public `master` over
  HTTPS if SSH auth is unavailable). If dirty, stop and report instead of
  overwriting work.
- Never hand-edit image digests or change pinned versions during deploy.

## 1. Sync and identify changes

1. Locally record the old HEAD, `git fetch origin`, `git pull --ff-only` on
   `master`; if local WIP blocks, stash and restore it. List changed files and
   non-merge commits since the old HEAD (`git diff --name-only <old>..HEAD`).
2. Confirm what is actually undeployed by comparing live state, since another
   machine/agent may have already deployed some or local HEAD may not match the
   last deploy:
   - srv0: `kubectl get helmcharts -A` versions and running workload/CronJob
     images vs repo.
   - vps0: `docker compose ... ps` / `docker inspect` image refs vs repo.
3. Map changed paths to targets/services:
   - `targets/srv0/chart/**` → `srv0` Helm release; image/chart changes map to
     the affected pods/workloads and HelmChart CRs. A Traefik HelmChart version
     change requires `bash scripts/apply-traefik-crds.sh` before `helm upgrade`;
     K3s/SUC/Kata changes have special steps in the docs.
   - `targets/srv0/compose/**` → srv0 host-network Compose sidecar(s); needs
     sudo/docker access on srv0, otherwise hand off.
   - `targets/vps0/compose/**`, `targets/vps0/authelia/**` → vps0 Compose
     services; if Authelia rules changed, run
     `bash targets/vps0/authelia/render.sh` before applying.
   - `targets/{pc,bigpc,rpi}/compose/**` → that host's Compose stack; deploy
     only when that host is accessible (or local sudo works), otherwise hand
     off exact commands.
   - `scripts/prereqs.sh` tool pins (e.g. `HELM_VERSION`): run prereqs on
     srv0/vps0 (with consent/access) and hand off the rest; verify
     `helm version --short`.
   - Docs/skills-only changes: no deployment needed.
4. Check whether systemd unit/env/overlay/prereqs changed vs just container
   images/config. Routine updates use direct `docker compose ... up -d <svc>`;
   restart `infra-compose.service` only if the unit, env, overlay, or prereqs
   changed or a full-stack restart is needed.

## 2. Validate

On each target's checkout after syncing, run:

```bash
bash scripts/validate.sh <target>
```

Validate srv0 and vps0 on those hosts with their real `config/` (pc can be
validated locally if its config exists; bigpc/rpi on their hosts). Stop on
validation failure and report; do not deploy an unvalidated target.

## 3. Deploy srv0 (K3s)

From `~/Main/Infra` on srv0 after syncing and validating (`set -e`):

```bash
# Only before a Traefik chart bump (or first install):
bash scripts/apply-traefik-crds.sh

tz="$(timedatectl show -p Timezone --value)"
helm upgrade --install srv0 targets/srv0/chart -n base --create-namespace \
  -f targets/srv0/chart/values.yaml -f config/srv0/values.yaml \
  --set-string platform.timezone="$tz" --set-string d4ta.timezone="$tz" \
  --dependency-update --timeout 15m
```

`helm upgrade` success is not rollout success. Verify:

```bash
kubectl get helmcharts -A
kubectl -n base get jobs --sort-by=.metadata.creationTimestamp | tail
# Wait for affected HelmChart helm-install-* Jobs to be Complete, then:
kubectl -n <ns> rollout status <deploy|sts|ds>/<name> --timeout=120s
kubectl get pods -A --no-headers | grep -vE 'Running|Completed' || echo "pods OK"
kubectl get --raw /readyz
kubectl get pvc -A --no-headers | grep -v Bound || echo "pvc OK"
kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp | tail -20
kubectl auth can-i --as=system:serviceaccount:platform:kube-state-metrics \
  list pods --all-namespaces   # must be yes
```

Check running workload/CronJob images match the merged tags/digests, and that
transient startup readiness warnings cleared. Clean up completed
helm-controller installer identities using the documented loop in
`docs/how-to/deploy.md` (delete only completed `helm-install-*` ServiceAccounts
and `helm-<ns>-<chart>` ClusterRoleBindings, never the Job).

If `targets/srv0/compose/**` changed and passwordless sudo/docker access exists
on srv0, apply only changed sidecar service(s) from `~/Main/Infra` using the
Operations block in `docs/how-to/deploy.md`:

```bash
sudo docker compose --env-file config/srv0/compose.env \
  -f targets/srv0/compose/compose.yaml \
  --env-file targets/srv0/compose/.env up -d <changed-service>
```

Prune after an image replacement (`sudo docker image prune -af --filter
until=336h`). If sudo is unavailable (normal for `imranr` on srv0), do not
attempt workarounds; include the exact command in the handoff.

## 4. Deploy vps0 (Compose)

Over SSH on vps0, sync `/root/Infra` to `origin/master`, then run
`bash scripts/validate.sh vps0`; run `bash targets/vps0/authelia/render.sh` if
Authelia rules changed. Apply only changed services with the unit's exact flags
(include the private overlay if present):

```bash
sudo docker compose -p vps0 \
  --env-file config/vps0/compose.env \
  -f targets/vps0/compose/compose.yaml \
  -f targets/vps0/compose/compose.private.yaml \
  --env-file targets/vps0/compose/.env \
  up -d <changed-services>
```

Verify `ps` health/state and that running images match repo digests (check
public-exposure tunnel health/handshakes if touched; sample recent logs for
changed auth/data services without dumping secrets). Run cleanup when sudo
works:

```bash
sudo docker image prune -af --filter until=336h
```

## 5. Handoff for targets without access

Clearly mark these as **not yet deployed** and print exact commands to run from
the target's Infra checkout, including pull/validate, direct apply, and prune.
Use the target's unit flags:

- pc:
  `sudo docker compose -p pc -f targets/pc/compose/compose.yaml --env-file targets/pc/compose/.env up -d <services>`
- rpi:
  `sudo docker compose -p rpi -f targets/rpi/compose/compose.yaml --env-file targets/rpi/compose/.env up -d <services>`
- bigpc:
  `sudo docker compose -p bigpc --env-file config/bigpc/compose.env -f targets/bigpc/compose/compose.yaml --env-file targets/bigpc/compose/.env up -d <service>`
- Every Compose target with an image replacement must also run
  `sudo docker image prune -af --filter until=336h`.
- srv0 sidecar without sudo: same srv0 Compose command above (and prune) in
  `~/Main/Infra`.
- Include verification commands (`docker compose ... ps`, health/logs, image
  check) and whether systemd restart is needed (usually no for routine image
  updates).

## 6. Final report

Report concisely:

1. Commits/changes pulled and which targets/services they affect.
2. Per target: **deployed** with live verification evidence (HelmChart
   versions/Jobs/rollouts/images, Compose ps/images/health, prune run) or
   **not deployed** with exact manual commands, verification, cleanup, and
   reason (no access/sudo).
3. Validation results and any warnings/errors/held items.
4. Note any checkout divergence/backup branches created.
