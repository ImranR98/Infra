#!/bin/bash
# DESC: Cross-repo Renovate inventory for the Infra repo and every APP_REPOS
# entry. Lists open Renovate PRs with their checks, recent app merges (for the
# app -> publish -> Infra refresh ordering), and failed default-branch CI runs.
# Uses the GitHub API only; never assumes an app checkout.
# Usage: list-prs.sh [--recent [HOURS]]   (default: 24h)
set -euo pipefail

usage() {
    echo "Usage: $(basename "$0") [--recent [HOURS]]"
    echo
    echo "Lists open Renovate PRs across INFRA_REPO and APP_REPOS with their"
    echo "checks, status, stability-days hold, and major flag, plus recent merged"
    echo "Renovate PRs and failed default-branch CI runs. Default recent window:"
    echo "24 hours. Requires curl + python3 and a GitHub token."
    exit 1
}

recent_hours=24
case "${1:-}" in
    "") ;;
    --recent)
        recent_hours="${2:-24}"
        case "$recent_hours" in
            '' | *[!0-9]*) usage ;;
        esac
        ;;
    *) usage ;;
esac

script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
repo_root="$(cd "$script_dir/../../../.." && pwd)"

# Repository lists and credentials come from scripts/repos.sh, which reads
# config/srv0/values.yaml — the same source the scheduled runner uses.
# shellcheck disable=SC1091
. "$repo_root/scripts/repos.sh"

origin="$(git -C "$repo_root" remote get-url origin 2>/dev/null || true)"
if [ -z "${INFRA_REPO:-}" ] && [ -n "$origin" ]; then
    INFRA_REPO="$(python3 - "$origin" <<'PY'
import re
import sys
match = re.search(r"github\.com[:/]([^/]+)/([^/]+?)(?:\.git)?$", sys.argv[1])
print(f"{match.group(1)}/{match.group(2)}" if match else "")
PY
)"
fi
if [ -z "${INFRA_REPO:-}" ] || [ -z "${APP_REPOS:-}" ]; then
    echo "Error: set INFRA_REPO and APP_REPOS in config/srv0/values.yaml or the environment." >&2
    echo "See targets/srv0/config_template/values.yaml." >&2
    exit 1
fi

# Resolve the token without printing it; repos.sh loads config values and falls
# back to GITHUB_TOKEN/GH_TOKEN when no configured token is available.
if [ -z "${GITHUB_TOKEN:-}" ]; then
    GITHUB_TOKEN="${RENOVATE_GITHUB_TOKEN:-${GH_TOKEN:-}}"
fi
if [ -n "${GITHUB_TOKEN:-}" ]; then
    export GITHUB_TOKEN
else
    echo "Error: no GitHub token found (GITHUB_TOKEN/RENOVATE_GITHUB_TOKEN/GH_TOKEN)." >&2
    exit 1
fi

export INFRA_REPO APP_REPOS="${APP_REPOS:-}"

exec python3 - "$recent_hours" <<'PY'
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

hours = int(sys.argv[1])
token = os.environ.get("GITHUB_TOKEN", "")
infra = os.environ["INFRA_REPO"]
apps = [repo.strip() for repo in os.environ.get("APP_REPOS", "").split(",") if repo.strip()]
repos = [infra] + [repo for repo in apps if repo != infra]
api = "https://api.github.com"
failed_conclusions = {"failure", "timed_out", "action_required", "startup_failure"}
since = datetime.now(timezone.utc) - timedelta(hours=48)


def get(url, attempt=1):
    request = urllib.request.Request(
        url,
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "User-Agent": "infra-renovate-inventory",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=25) as response:
            return json.load(response)
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403, 404) or attempt >= 3:
            raise
        import time

        time.sleep(2)
        return get(url, attempt + 1)
    except Exception:
        if attempt >= 3:
            raise
        import time

        time.sleep(2)
        return get(url, attempt + 1)


def parse_ts(value):
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except ValueError:
        return None


def is_renovate(pr):
    branch = str((pr.get("head") or {}).get("ref", ""))
    labels = [label.get("name") for label in pr.get("labels") or []]
    return branch.startswith("renovate/") or "deps" in labels


def commit_status(repo, sha):
    try:
        data = get(f"{api}/repos/{repo}/commits/{sha}/status")
    except Exception:
        return "unavailable", "unavailable"
    statuses = data.get("statuses") or []
    status = data.get("state", "unknown") if statuses else "none"
    stability = next(
        (
            item.get("state", "unknown")
            for item in statuses
            if item.get("context") == "renovate/stability-days"
        ),
        "missing",
    )
    return status, stability


def actions_check_jobs(repo, sha):
    runs = get(
        f"{api}/repos/{repo}/actions/runs?head_sha={sha}&per_page=100"
    ).get("workflow_runs", [])
    runs.sort(
        key=lambda run: (run.get("created_at") or "", run.get("id") or 0),
        reverse=True,
    )
    jobs = []
    seen = set()
    for run in runs:
        run_jobs = get(
            f"{api}/repos/{repo}/actions/runs/{run['id']}/jobs?per_page=100"
        ).get("jobs", [])
        for job in run_jobs:
            name = job.get("name") or "?"
            if name in seen:
                continue
            seen.add(name)
            jobs.append(
                {
                    "name": name,
                    "status": job.get("status"),
                    "conclusion": job.get("conclusion"),
                    "html_url": job.get("html_url") or "",
                }
            )
    return jobs


def check_summary(repo, pr):
    sha = pr["head"]["sha"]
    source = "check-runs"
    try:
        checks = get(
            f"{api}/repos/{repo}/commits/{sha}/check-runs?per_page=100"
        ).get("check_runs", [])
    except Exception as check_exc:
        try:
            checks = actions_check_jobs(repo, sha)
            source = "actions"
        except Exception as action_exc:
            return (
                f"checks: unavailable (check-runs: {check_exc}; "
                f"actions: {action_exc})"
            )
    failed = [check for check in checks if check.get("conclusion") in failed_conclusions]
    pending = [check for check in checks if check.get("status") != "completed"]
    test = next((check for check in checks if check.get("name") == "test"), None)
    test_state = (
        test.get("conclusion") or test.get("status") if test else "missing"
    )
    other_checks = [
        f"{check.get('name')}={check.get('conclusion') or check.get('status')}"
        for check in checks
        if check.get("name") != "test"
    ]
    status, stability = commit_status(repo, sha)
    detail = "; ".join([f"test={test_state}", *other_checks[:4]])
    if source != "check-runs":
        detail += f"; source={source}"
    lines = [
        f"checks: {len(failed)} failed, {len(pending)} pending; "
        f"{detail}; status={status}; stability={stability}"
    ]
    for check in failed[:5]:
        lines.append(
            f"    - {check.get('name')}: {check.get('conclusion')} {check.get('html_url') or ''}".rstrip()
        )
    for check in pending[:5]:
        lines.append(f"    - {check.get('name')}: {check.get('status')}")
    return "\n".join(lines)


def recent_merges(repo, cutoff):
    try:
        prs = get(f"{api}/repos/{repo}/pulls?state=closed&per_page=100&sort=updated&direction=desc")
    except Exception as exc:
        return f"recent merges: unavailable ({exc})"
    merged = []
    for pr in prs:
        if not is_renovate(pr) or not pr.get("merged_at"):
            continue
        merged_at = parse_ts(pr.get("merged_at"))
        if merged_at is None or merged_at < cutoff:
            continue
        merged.append(
            f"  MERGED #{pr['number']} sha={pr.get('merge_commit_sha') or '?'} "
            f"at={pr['merged_at']} {pr.get('title', '')[:110]}"
        )
    if not merged:
        return f"recent merges ({hours}h): none"
    return f"recent merges ({hours}h): {len(merged)}\n" + "\n".join(merged)


def ci_failures(repo, branch):
    try:
        runs = get(
            f"{api}/repos/{repo}/actions/runs?branch={urllib.parse.quote(branch)}&event=push&per_page=100"
        ).get("workflow_runs", [])
    except Exception as exc:
        return f"CI failures (48h): unavailable ({exc})"
    newest = {}
    for run in runs:
        created = parse_ts(run.get("created_at"))
        if created is None or created < since:
            continue
        key = run.get("workflow_id")
        if key not in newest or created > newest[key][0]:
            newest[key] = (created, run)
    failures = [run for _, run in newest.values() if run.get("conclusion") == "failure"]
    if not failures:
        return "CI failures (48h): none"
    lines = [f"CI failures (48h): {len(failures)}"]
    for run in failures[:5]:
        lines.append(f"  - {run.get('name')} {run.get('html_url')}")
    return "\n".join(lines)


exit_code = 0
for repo in repos:
    try:
        meta = get(f"{api}/repos/{repo}")
        branch = meta["default_branch"]
        prs = [
            pr
            for pr in get(f"{api}/repos/{repo}/pulls?state=open&per_page=100")
            if is_renovate(pr)
        ]
        kind = "infra" if repo == infra else "app"
        print(f"\n== {repo} ({kind}) default={branch}")
        print(f"open Renovate PRs: {len(prs)}")
        for pr in sorted(prs, key=lambda item: item["number"]):
            detail = get(f"{api}/repos/{repo}/pulls/{pr['number']}")
            labels = ",".join(label["name"] for label in detail.get("labels") or []) or "-"
            mergeable = detail.get("mergeable_state") or ("mergeable" if detail.get("mergeable") else "unknown")
            title = detail.get("title", "")
            body = detail.get("body") or ""
            # Renovate's PR table carries the authoritative update type; labels
            # are not consistently added, so a title/label check alone misses
            # majors (for example a Node 24 -> 26 Dockerfile bump).
            major = "yes" if (
                "(major)" in title.lower()
                or "major" in [
                    label.get("name", "").lower() for label in detail.get("labels") or []
                ]
                or re.search(r"\|\s*major\s*\|", body, re.IGNORECASE)
            ) else "no"
            print(
                f"  #{detail['number']} {detail['head']['ref']} "
                f"created={detail['created_at'][:10]} updated={detail['updated_at'][:10]} "
                f"mergeable={mergeable} major={major} labels={labels}"
            )
            print(f"    {title[:120]}")
            print(f"    head={detail['head']['sha']}")
            print("    " + check_summary(repo, detail).replace("\n", "\n    "))
        print(recent_merges(repo, datetime.now(timezone.utc) - timedelta(hours=hours)))
        print(ci_failures(repo, branch))
    except Exception as exc:
        print(f"\n== {repo}: unavailable ({exc})")
        exit_code = 1

sys.exit(exit_code)
PY
