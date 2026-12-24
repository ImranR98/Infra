# PR ops reference: risk, troubleshooting, deploy/verify

## Risk tiers and criticality

| Magnitude | Examples | Baseline |
|---|---|---|
| Digest/pin refresh | `latest@sha256:` bumps, grouped `docker-digests` | Tier A (standard/elevated), B (critical) |
| Patch | `1.2.3` → `1.2.4` | Tier A/B |
| Minor | `1.2.0` → `1.3.0` | Tier B (critical: C) |
| 0.x minor | `0.5.3` → `0.6.0` | Tier B/C — read changelog |
| Major | `2.x` → `3.x` | Tier C |
| Kubernetes minor | k3s Plan `1.36` → `1.37` | Tier C |
| Helm chart version | HelmChart CR `version:` bumps, vendored charts | Tier B/C — check upstream values changes |

**Critical** (cut access/auth/storage/cluster/alerting): k3s + Plans,
Traefik/Gateway/CRDs, Authelia (srv0/vps0), cert-manager, NFS server/
csi-driver-nfs/host-volumes, public-exposure tunnel, CrowdSec, coredns, Grafana,
DB engines (authelia DB, immich-postgres, clickhouse, nextcloud DB).
**Elevated**: immich, nextcloud, jellyfin, homeassistant, frigate, mosquitto,
open-webui, headlamp, navidrome, linkwarden, freshrss, opencanary; user-facing
first-party apps (`APP_REPOS`) with data/auth. **Standard**: self-contained tools
(dozzle, metube, uptime-kuma, plausible, shlink, opodsync, syncthing,
socket proxies); small first-party tools.

Tier rules: **A** merge autonomously (digest/patch standard/elevated; minor
standard). **B** research then merge if clean (minor elevated; digest/patch
critical; 0.x/chart with no breaking signals). **C** user consent (app/Infra
major, k8s minor, 0.x breaking/manual migration, critical minor+, DB engines).
**Infra PRs** always human gate (separate from deploy consent). Escalate when
unsure; Tier C merge and deploy are separate asks.

## Research recipes and couplings

- **k3s/Plan**: check GitHub release tag (`prerelease`, `published_at`,
  changelog: Traefik/Gateway/containerd/etcd/helm-controller) and open
  regressions; rolling node upgrade needs backup/maintenance window.
- **App minors/0.x**: read release notes for breaking config/env/migrations;
  DB migrations automatic/additive (low risk) vs manual/destructive (Tier C).
  App merge → squash → default-branch publish (`:sha` verified, `:latest`
  promoted) → next Renovate run opens Infra digest PR. Green `test` only built a
  local image; docs/workflow/Renovate-only merges skip publish. `stability-days:
  pending` is legacy; let Renovate rebase.
- **Digest refreshes under floating tags**: Docker Hub tags API or ghcr token +
  manifest HEAD to verify digest; read `org.opencontainers.image.version` to
  identify version; a pinned digest may lag current `latest` (still valid).
- **Channel-only**: no release-age hold; first-party `ghcr.io/imranr98/**` app
  images, LinuxServer `latest`, llama.cpp channel tags, temporary Bitnami
  DB/kubectl pins are digest-pinned and reviewed at rollout gate. Prefer
  immutable version tags; add allowlist exception only with evidence.
- **Helm charts**: check changelog removed/renamed values/defaults; run
  `validate.sh srv0` (renders single chart, rejects `<no value>`).

Gotchas: immich server + ML move together (same `vX.Y.Z`; ML `-rocm`); grouped
digest PRs verify each image; majors blocked for postgres/clickhouse/fedora/helm
(unexpected PR → Tier C investigation); k3s Plan bumps roll bundled
Traefik/coredns — confirm HelmChartConfig customizations/plugins/Gateway; storage
classes `nfs-apps` default, `local-apps` RWO local, static `hostpath` pinned;
app publish failures block Infra pin; compose syncthing/llama and srv0 K3s
syncthing Renovate-managed; `scripts/check-images.sh` enforces tags+digests and
channel-only allowlist; Home Assistant Frigate/Advanced Camera Card pins are
github-releases-managed; k3s Plan deploy done only when both Plans COMPLETE and
nodes Ready.

## Runner and publish troubleshooting

Gather evidence:
```bash
bash .agents/skills/renovate/scripts/health.sh; echo "exit=$?"
bash .agents/skills/renovate/scripts/list-prs.sh --recent 24
```
`health.sh` reports CronJob last schedule/success, newest Job/pod
attempts, Renovate `ERROR:`/`WARN:` lines (no `==> [n/9]` phases in pure run).
`list-prs.sh` reads PR checks via check-runs when permitted, falling back to
Actions workflow-run jobs for private repos where the token lacks Checks read;
commit-status reads still provide `renovate/stability-days`.
Exit 2 → unlock kubeconfig (`scripts/kubeconfig-unlock.sh`). Manual:
`kubectl -n base get cronjob renovate`, `get jobs --sort-by=.metadata.creationTimestamp`,
`get pods -l app=renovate -o wide`, logs grep `^ ?(ERROR|WARN):`. Never paste
whole logs/secrets.

| Symptom | Check | Action |
|---|---|---|
| 401/403/bad credentials | Renovate log | expired/under-scoped `RENOVATE_TOKEN`; ask before rotating; never print |
| 429/rate limit | log/GitHub status | wait next 6h run; check rate limit |
| config-validation / Cannot find preset | log, app `renovate.json` | fix app config/shared preset; validate |
| Repository has invalid config | log | fix that repo; others continue |
| OOMKilled/exit 137 | pod termination | capture evidence; propose memory bump (consent) |
| ImagePullBackOff | pod events | pinned image unavailable; check registry/network |
| Job active >2h | Job/pod age | `activeDeadlineSeconds: 7200`; inspect before deleting |
| Failed with logs gone | `failedJobsHistoryLimit: 3` | use Grafana alert/Loki; rerun one-off after fix |

Failed pod + successful retry = `RECOVERED`; alert fires only for finally-failed
Job. App PR failures:
- Open-but-unmerged: merge ready non-major if required check success,
  `stability` success/missing, mergeable.
- `stability=pending`: stale legacy branch; let Renovate rebase; do not merge.
- Red app PR: fix app CI; do not merge. Renovate auto-merge failure: confirm
  required check/stability/mergeable; 405/409 = conflict/race, leave open.
- No publish job/config-only: merge if checks pass; nothing to pin.
- Publish failed: `:latest` not moved; fix app CI; never claim pinned/deployed.
- Publish skipped/no run: likely `paths-ignore` (docs/workflow/Renovate);
  no image changed.
- Infra pin missing after successful publish: run `bash scripts/renovate.sh
  infra`, re-run `list-prs.sh`; never hand-edit digest.
- Infra refresh failures: read Job log; `NO_NEW_PR` = no digest changed; timeout
  = inspect/retry after finish; never refresh while app publish/Renovate Job in
  flight.
- Infra PR red validate: fetch PR ref locally, reproduce `validate.sh <target>`;
  missing required check = workflow did not run; conflicted PR leave to Renovate;
  fixture failures are repo fixes.

Repair policy: autonomous = health/inventory/log reading, merge green app PRs via
API, refresh Infra on demand, diagnose missing updates, validate touched targets,
report blockers. Ask first = Infra merge/deploy (deploy only if you have target
access; otherwise report manual commands), rotate token/credentials/secret,
edit shared preset/app CI/runner/skill, add channel-only allowlist package,
suspend/delete Jobs, raise limits, force-push, change protection. Never merge
red/stability-held/unapproved Infra PR, hand-edit digest, bypass check/protection,
assume app checkout, print secrets/full logs.

Rerun full Renovate (after cause fixed) via
`kubectl -n base create job --from=cronjob/renovate "renovate-manual-$(date -u +%Y%m%d%H%M%S)"`
then logs; runner is CronJob image with env/Secret inputs only.

## Deploy & verify

Preconditions: `master` pushed; `validate.sh <target>` clean; Infra PR approved
and merged locally; you actually have access to the target (srv0 unlock active
via `kubeconfig-unlock.sh`, vps0 over SSH, or local/sudo Compose access on
pc/bigpc/rpi); no uncommitted changes that helm would render; remote checkouts
`git pull` first. If you lack access or permissions, do not deploy or try to
work around the restriction: complete all accessible work, then present your
findings and the exact manual deployment/verification/cleanup commands the user
still needs to run.

App image → Infra pin order: app PR merged (squash; never while stability
pending) → publish verifies `:sha` promotes `:latest` → next Renovate run opens
Infra digest PR (or `scripts/renovate.sh infra`) → validate/approve/merge/deploy.

Tooling pin `HELM_VERSION`: after merge run `bash scripts/prereqs.sh` on srv0 +
vps0 (over SSH if needed) and print for pc/bigpc/rpi; upgrades mismatched helm
including user-local binary; verify `helm version --short` on each host.

**Compose apply + cleanup** — for routine image/config updates, apply with the
target's direct `sudo docker compose ... up -d <changed-service>` command using
the flags embedded in `infra-compose.service` (run from repo root), not
`systemctl restart infra-compose.service`; use a systemd restart only when the
unit, env files, overlay, machine facts/prereqs changed, or a full-stack restart
is explicitly needed. Always pair the apply command—including printed pending
commands for pc/bigpc/rpi—with cleanup:
`sudo docker image prune -af --filter until=336h` (matches vps0 timer; keeps
recent rollback digests). Run cleanup where access exists when `sudo -n true`,
else print it; never omit it just because the apply command was printed. Use the
unit's flags (`-p <target>`, config env only where present, `.env` last, vps0
private overlay) and scope `up -d` to the changed service(s), e.g.:
- pc: `sudo docker compose -p pc -f targets/pc/compose/compose.yaml --env-file targets/pc/compose/.env up -d <service>`
- bigpc: `sudo docker compose -p bigpc --env-file config/bigpc/compose.env -f targets/bigpc/compose/compose.yaml --env-file targets/bigpc/compose/.env up -d <service>`

Kubernetes uses kubelet GC.

**srv0 (K3s)** — use canonical block in
[Deploy and verify](../../../../docs/how-to/deploy.md). One
`helm upgrade --install srv0 targets/srv0/chart -n base --create-namespace -f
targets/srv0/chart/values.yaml -f config/srv0/values.yaml --dependency-update
--timeout 15m`; cleanup helm-controller installer identities; verify with
[Deploy and verify](../../../../docs/how-to/deploy.md). Apply
Traefik CRD helper before a Traefik bump. If existing resource ownership moved
into `srv0`, update Helm annotations and use `--take-ownership
--force-conflicts`; immutable selector changes need workload recreation.

**srv0 compose sidecars** — host-network public-exposure client separate from
K3s; use Operations block; needs `sudo` (if non-interactive unavailable, print
commands); prune after image replace.

**vps0** — ask user for SSH target + repo path each run; verify checkout:
`ssh -A <user@host> 'set -e; cd <repo> && git pull --ff-only && bash scripts/validate.sh vps0'`,
then apply changed services with the direct `sudo docker compose -p vps0
--env-file config/vps0/compose.env -f targets/vps0/compose/compose.yaml -f
targets/vps0/compose/compose.private.yaml --env-file
targets/vps0/compose/.env up -d <services>` command (include the private overlay
if present; restart `infra-compose.service` only if the unit/env/overlay/prereqs
changed); run `targets/vps0/authelia/render.sh` first if Authelia rules changed
(`validate.sh` fails if rendered config stale); confirm health via `docker
compose ... ps`; always prune old images with `sudo docker image prune -af
--filter until=336h`; `-A` only needed for git auth.

**pc/rpi/bigpc** — print `git pull`, `validate.sh`, the direct `sudo docker
compose ... up -d <changed-service>` command (flags as in the unit; pc/rpi have
no config env; bigpc keeps both env files), and the cleanup command `sudo docker
image prune -af --filter until=336h`; do not run.

Verification checklist:
- `kubectl get pods -A --no-headers | grep -vE 'Running|Completed'` — only
  pre-existing failures, investigate new;
- `kubectl -n apps rollout status deploy/<name> --timeout=120s` affected apps;
- `kubectl get helmcharts -A` no FAILED; check install Jobs/pods/Warning events;
- `kubectl get pvc -A --no-headers | grep -v Bound` — none unbound/lost;
- `kubectl get --raw /readyz` = `ok`;
- Warning events no new post-deploy issues;
- running images match merged tags (StatefulSets via `get statefulset`);
- KSM check: `kubectl auth can-i --as=system:serviceaccount:platform:k8s-monitoring-kube-state-metrics list pods --all-namespaces` = yes;
- Compose: `docker compose ... ps` healthy, logs tail for auth/data services;
  prune ran/reported;
- public edge representative host + control-plane request;
- never print `helm get values`/manifest or Secret YAML (AR-17).

### Upgrade-watch playbook (K3s Plans)

1. Deploy `srv0`; both Plans flip to new version, controller creates
   `apply-server-plan-*`/`apply-agent-plan-*` Jobs (concurrency 1, cordon on).
2. Agent-plan waits for server-plan.
3. Watch `kubectl -n system-upgrade get plans,jobs,pods`; during node restart
   original job pod goes `Unknown` and replacement spawns — expected.
4. Nodes `SchedulingDisabled` → `Ready` at new version (~4 min/node).
5. When both COMPLETE + nodes Ready/uncordoned, rerun verification checklist.
6. K3s restart clears kubeconfig ACL — re-run `kubeconfig-unlock.sh`.
7. To watch through API blip, snapshot unlocked kubeconfig to a 0600 temp file
   (`install -m 600 /etc/rancher/k3s/k3s.yaml /tmp/k3s-watch.yaml`, use
   `KUBECONFIG=/tmp/k3s-watch.yaml`, delete when done). Never change real file
   permissions or leave permanent `KUBECONFIG`.

Troubleshooting: stalled Plan → inspect `get plans -o yaml` and job logs, check
node `systemctl status k3s`/journal rather than forcing; pre-existing failures
(e.g. nightly backup) triage separately; orphaned Unknown/Error pods safe to
delete once owning Job Complete/Failed; failed app publish fixes app CI, not
Infra.
