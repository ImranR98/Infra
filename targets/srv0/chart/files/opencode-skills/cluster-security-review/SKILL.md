---
name: cluster-security-review
description: Review Kubernetes cluster logs, events, Falco alerts, Prometheus metrics, and Grafana alerts for a time window (default "since last review") and report suspicious or noteworthy findings. Use when asked to review cluster logs/alerts, check for suspicious activity, investigate recent anomalies, or run a periodic cluster health/security review; accepts relative or absolute time windows.
---

# Cluster Security Review

Read-only periodic review of the K3s cluster through the sandbox's read-only
Kubernetes account and the in-cluster observability endpoints.

## Hard rules

- **Read-only only.** Never create, update, patch, delete, scale, exec, attach,
  or port-forward anything in the cluster. Do not run mutating `kubectl`
  commands or change Grafana/Prometheus/Loki state.
- Never read Secrets, print `$GRAFANA_TOKEN`/passwords/Authorization headers, or
  copy raw credentials from logs into the report. Redact tokens, cookies,
  API keys, and sensitive headers in any excerpt.
- Only write the local review marker described below and fast-forward the local
  Infra checkout as described in "Sync the Infra repository"; do not write into
  the cluster or other repository workspaces unless the user asks for a report
  file or requests a repository change.
- If the user asks for changes to the Infra repository, the sandbox has `gh`
  and git HTTPS authenticated via `GH_TOKEN`; clone the repository, make the
  requested changes following its rules, and push them. If the token is missing
  or lacks the permissions needed for the operation, tell the user instead of
  attempting workarounds.
- Report missing permissions/data sources as coverage limitations, not as
  no-findings. Treat ConfigMap content as potentially sensitive and inspect
  only what is relevant (for example Falco's custom rules).
- Use concise, redacted evidence. Do not dump huge log ranges or raw
  `output_fields`; summarize and sample.

## Sync the Infra repository

At the start of every review, before collecting cluster data, pull the latest
commits from the Infra repository (`$HOME/workspace/Infra`). It is the canonical
source for this skill
(`targets/srv0/chart/files/opencode-skills/cluster-security-review/SKILL.md`),
chart rules, Falco exceptions, and security references; a relevant file or the
skill itself may have been updated since the sandbox started.

- Run `git -C "$HOME/workspace/Infra" pull --ff-only` (or `git fetch origin`
  followed by a fast-forward merge) on the current branch, even for a routine
  review. Do not use forced updates, reset, or stash.
- If the checkout is missing, has uncommitted changes, has diverged, or the
  fetch fails, do not overwrite local work; report it as a coverage limitation
  and continue with the current checkout.
- If the pull brings in changes to this skill, re-read the repo's copy of
  `SKILL.md` and follow it for this review; skim `docs/reference/security.md`
  (accepted risks) and any changed decision/rule files relevant to the review.
  If the repo copy differs from the currently loaded skill, note the drift in
  the report.

## Time window ("since last" by default)

- State marker: `$HOME/.local/state/opencode/cluster-review/last-reviewed`
  (UTC RFC3339 timestamp, e.g. `2026-12-23T13:00:00Z`).
- If the user specifies a period, honor it:
  - relative: `last 6h`, `last 2 days`
  - absolute: `since 2026-12-20 10:00 UTC`, or a start/end range
- Otherwise default to **since last review**: start = marker timestamp, end =
  current UTC time.
- If no marker exists, fall back to the last 24 hours and state that in the
  report.
- Always compute and state the exact UTC start/end window in the report.
- Loki rejects query ranges over 24h. Split longer windows into consecutive
  ≤24h segments and paginate with a practical line limit.
- After a successful review, update the marker to the current UTC time when the
  window ends at "now" (default/relative or custom window ending now). Do not
  advance the marker for a historical custom window that ended in the past.
  Create the state directory if needed.

## Collection workflow

### 1. Kubernetes state and events

Use read-only `kubectl` (the kubeconfig is already configured):

- `kubectl get nodes -o wide` and node conditions (`Ready`, `MemoryPressure`,
  `DiskPressure`, `PIDPressure`).
- `kubectl get pods -A -o wide` and inspect restarts/statuses/reasons; identify
  CrashLoopBackOff, OOMKilled, Evicted, ImagePullBackOff, Pending/Unknown pods,
  and unusually high restart counts.
- Workload health: `get deployments,statefulsets,daemonsets,replicasets -A`;
  compare desired vs ready and check rollout conditions.
- Events in the window: `kubectl get events -A --sort-by=.lastTimestamp -o wide`
  (remember Kubernetes event retention is short).
- Certificates/expiry, PVC/PV status, NetworkPolicies, HelmChart status, and
  failed Jobs/CronJobs.
- Pod logs for unhealthy/restarted pods with `kubectl logs -n NAMESPACE POD
  --since-time=START --timestamps` (and `--previous -c CONTAINER` for a prior
  crash). Avoid dumping entire logs; summarize and sample relevant errors.

### 2. Falco

- Query Loki for Falco events in the window:
  selector `{namespace="platform", app="falco", container="falco"}`.
- Parse JSON logs and summarize by priority, rule, namespace, pod, process, and
  time. Focus on `Warning`, `Error`, `Critical`, `Alert`, `Emergency`; inspect
  `Notice` trends only when useful. Redact/truncate raw output; avoid printing
  full command lines/secrets.
- Check Prometheus for detection health:
  `up{job="falco-metrics"}` and
  `falcosecurity_scap_n_drops_total`.
- If useful, inspect the Falco custom-rules ConfigMap to understand rule
  semantics/known noisy rules, but do not dump unrelated ConfigMaps.
- Remember Falco host eBPF does not observe syscalls inside Kata microVMs;
  failures/events from those workloads will not appear in Falco.

### 3. Loki logs

- Base URL: `http://loki.base.svc.cluster.local:3100`
  (query API `/loki/api/v1/query_range`; use `curl` with URL-encoded params and
  `python3` for JSON parsing; never enable shell tracing).
- Search the window for error/failure/timeout/panic/OOM, permission/network
  denials, authentication failures, unusual connection patterns, crash
  patterns, and repeated restarts. Start broad in small samples, then narrow by
  namespace/pod/pattern.
- Include relevant platform/edge/application logs available in Loki
  (Falco, Authelia, CrowdSec, Traefik, workloads). Aggregate counts/spikes
  before sampling lines; correlate timestamps across sources.

### 4. Prometheus and Grafana

- Prometheus: `http://prometheus.base.svc.cluster.local:9090`
  - Use `/api/v1/query` and `/api/v1/query_range` with the review window.
  - Check `up == 0`/target health, scrape failures, container restart deltas
    (`kube_pod_container_status_restarts_total`), node conditions, disk/memory/
    CPU pressure, certificate expiry metrics, and Falco metrics.
- Grafana: `http://grafana.base.svc.cluster.local` with the read-only Viewer
  token in `$GRAFANA_TOKEN` (`Authorization: Bearer $GRAFANA_TOKEN`; never print
  it):
  - Current/firing alerts: `/api/alertmanager/grafana/api/v2/alerts`
  - Provisioned alert rules: `/api/v1/provisioning/alert-rules`
  - Recent annotations for alert context: `/api/annotations?from=<ms>&to=<ms>`
  - If an endpoint denies access, report it as a coverage limitation; do not
    attempt privilege escalation or admin credentials.

### 5. Everything Else

- The checks above are a baseline, not an exhaustive checklist. After them, use
  judgment and check anything else you think may be worth checking for this
  window and cluster state. Examples: new or changed workloads/routes, public
  exposures that bypass forward-auth (confirm unauthenticated requests return
  401/403), RBAC or anonymous API access, TLS/certificate problems,
  NetworkPolicy or storage-permission drift, failed/odd CronJobs, unexpected
  images/hostPath/privileged mounts, config drift, or unusual metric/log
  patterns not covered above.
- Follow the same read-only and redaction rules. Prefer focused, evidence-backed
  checks over broad dumps; report what you checked and anything notable with
  severity and redacted evidence. Note inconclusive or blocked extra checks as
  coverage limitations.

### 6. Coverage limitations to state when relevant

- No Secrets access; no Kubernetes audit logs (host-local, not shipped);
  no host/vps0/Compose logs outside Loki; no Falco visibility inside Kata
  microVMs; no `kubectl exec`/port-forward. Current alerts from Grafana are not
  historical; use Loki/Prometheus for history.

## Analysis and report

Rank findings by severity: `Critical`, `High`, `Medium`, `Low`, `Info`.
Separate observed facts from hypotheses. Do not over-report benign noise
(probe failures, known app/test jobs, expected cron/restarts) as security
issues.

Report format:

1. **Window:** start/end UTC and whether it came from the marker, fallback, or
   user request.
2. **Coverage:** sources successfully queried and any gaps/denied endpoints.
3. **Summary:** concise verdict (suspicious activity found / nothing notable /
   notable reliability issues).
4. **Findings** (if any): severity, UTC timestamps, component/namespace/pod,
   redacted evidence, why it matters, and a read-only suggested next check.
5. **Noise/notes:** observed benign/expected patterns.
6. **State:** whether `last-reviewed` was updated and to what time.

If nothing suspicious appears, say so plainly and summarize the negative checks
performed. When a follow-up needs a change or deeper access, recommend it
instead of performing it.
