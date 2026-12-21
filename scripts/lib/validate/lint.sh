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

# check_doc_links — Markdown links/anchors, explicit repo paths, and ADR shape.
check_doc_links() {
    command -v python3 >/dev/null 2>&1 || return 0
    python3 - "$INFRA_ROOT" <<'PY'
import os, re, subprocess, sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
files = []
docs_dir = root / 'docs'
if docs_dir.exists():
    files.extend(p for p in docs_dir.rglob('*.md') if p.is_file())
for rel in ('README.md', 'AGENTS.md'):
    p = root / rel
    if p.exists():
        files.append(p)
for p in sorted(root.glob('targets/*/README.md')) + sorted(root.glob('targets/*/compose/README.md')):
    files.append(p)
for p in sorted((root / '.agents').rglob('*.md')) if (root / '.agents').exists() else []:
    files.append(p)
files = sorted(set(files))

def slug(text):
    text = re.sub(r'`([^`]*)`', r'\1', text.strip().lower())
    text = re.sub(r'\[([^\]]+)\]\([^)]*\)', r'\1', text)
    text = re.sub(r'[^\w\s-]', '', text)
    return re.sub(r'\s', '-', text)

anchors = {}
for f in files:
    seen = {}
    hs = set()
    for line in f.read_text(encoding='utf-8').splitlines():
        m = re.match(r'^#{1,6}\s+(.*)', line)
        if m:
            s = slug(m.group(1))
            if s in seen:
                seen[s] += 1
                s = f'{s}-{seen[s]}'
            else:
                seen[s] = 0
            hs.add(s)
    anchors[f] = hs

bad = 0
def err(msg):
    global bad
    print(f'validate: ERROR: {msg}', file=sys.stderr)
    bad = 1

link_re = re.compile(r'\[[^\]]*\]\(([^)]+)\)')
code_re = re.compile(r'`([^`]+)`')
for f in files:
    relf = f.relative_to(root)
    text = f.read_text(encoding='utf-8')
    for m in link_re.finditer(text):
        raw = m.group(1).strip()
        if not raw or raw.startswith(('http://', 'https://', 'mailto:')):
            continue
        target, _, frag = raw.partition('#')
        if not target:
            if frag not in anchors.get(f, set()):
                err(f'missing anchor in {relf}: {raw}')
            continue
        path = (f.parent / target).resolve()
        if not path.exists():
            err(f'broken doc link in {relf}: {raw}')
        elif frag and path.suffix == '.md' and frag not in anchors.get(path, set()):
            err(f'missing anchor in {relf}: {raw}')
    if '.agents' in relf.parts:
        continue
    for m in code_re.finditer(text):
        span = m.group(1).strip().rstrip('.,;:')
        if not span.startswith(('targets/', 'scripts/', 'docs/', '.github/')):
            continue
        if any(c in span for c in '*{}$<>') or ' ' in span:
            continue
        path = root / span.split('#', 1)[0]
        if not path.exists():
            # Generated/local-only paths (for example compose/.env or built
            # chart dependencies) are intentionally absent in a fresh clone.
            relpath = path.relative_to(root).as_posix()
            ignored = subprocess.run(
                ['git', '-C', str(root), 'check-ignore', '-q', '--', relpath],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            if ignored.returncode == 0:
                continue
            err(f'missing repo path in {relf}: {span}')

# ADR shape and index coverage.
adr_dir = docs_dir / 'decisions'
if adr_dir.exists():
    index = (adr_dir / 'README.md').read_text(encoding='utf-8') if (adr_dir / 'README.md').exists() else ''
    for adr in sorted(adr_dir.glob('[0-9][0-9][0-9][0-9]-*.md')):
        t = adr.read_text(encoding='utf-8')
        for marker in ('**Status:**', '## Context', '## Decision', '## Revisit trigger', '## References'):
            if marker not in t:
                err(f'ADR missing {marker}: {adr.relative_to(root)}')
        if adr.name not in index:
            err(f'ADR not linked from decisions index: {adr.relative_to(root)}')

sys.exit(bad)
PY
}
