#!/bin/bash
# Validation module: shellcheck, yamllint, and documentation link checks.


check_shell_yaml() {
    local ok=1
    if command -v shellcheck >/dev/null 2>&1; then
        if ! find "$INFRA_ROOT/scripts" "$INFRA_ROOT/targets" -name '*.sh' -print0 |
            xargs -0 shellcheck; then
            _err "ERROR: shellcheck failed"
            ok=0
        fi
    fi
    if command -v yamllint >/dev/null 2>&1; then
        local yaml_out
        local -a yaml_files=()
        while IFS= read -r f; do
            yaml_files+=("$f")
        done < <(find "$INFRA_ROOT/targets" \
            \( -path '*/templates' -o -path '*/templates/*' -o -path '*/charts' -o -path '*/charts/*' \) -prune -o \
            -type f \( -name '*.yaml' -o -name '*.yml' \) ! -name 'compose.private.yaml' -print | sort)
        if [ ${#yaml_files[@]} -gt 0 ] && ! yaml_out=$(yamllint -c "$INFRA_ROOT/.yamllint" "${yaml_files[@]}" 2>&1); then
            echo "$yaml_out" >&2
            _err "ERROR: yamllint failed"
            ok=0
        fi
    fi
    [ "$ok" = 1 ]
}

# check_doc_links — relative Markdown links in docs and root docs must resolve.
check_doc_links() {
    command -v python3 >/dev/null 2>&1 || return 0
    python3 - "$INFRA_ROOT" <<'PY'
import os, re, sys
root = sys.argv[1]
files = []
for dirpath, _, names in os.walk(os.path.join(root, 'docs')):
    for n in names:
        if n.endswith('.md'):
            files.append(os.path.join(dirpath, n))
for n in ('README.md', 'AGENTS.md'):
    p = os.path.join(root, n)
    if os.path.exists(p):
        files.append(p)
bad = 0
link_re = re.compile(r'\[[^\]]*\]\(([^)]+)\)')
for f in sorted(files):
    try:
        text = open(f, encoding='utf-8').read()
    except OSError:
        continue
    for m in link_re.finditer(text):
        raw = m.group(1).strip()
        if not raw or raw.startswith(('http://', 'https://', 'mailto:', '#')):
            continue
        target = raw.split('#', 1)[0]
        if not target:
            continue
        path = os.path.normpath(os.path.join(os.path.dirname(f), target))
        if not os.path.exists(path):
            print(f'validate: ERROR: broken doc link in {os.path.relpath(f, root)}: {raw}', file=sys.stderr)
            bad = 1
sys.exit(bad)
PY
}
