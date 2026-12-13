#!/bin/bash
# DESC: Validate one target's configuration. For targets with a
# config_template/ folder: every template file must have its filled counterpart
# in config/<target>/ (same relative path) with no leftover placeholders; the
# helm values (values.yaml) and compose env (compose.env) additionally get
# key-completeness checks against the template. Targets with a k3s chart get
# helm lint + both-scope template renders ('<no value>' rejected) plus edge
# certificate/route/ExternalName/RBAC checks; compose mounts under ../../../config/
# must exist. Variable NAMES and paths only are printed — values never reach
# stdout/stderr. Runs from any machine; the host-gated deploy preconditions
# (Compose machine-fact .env, srv0 runtime state and cluster access) run only
# on the target machine. The one write is vendoring the gitignored Helm chart
# dependency into targets/<t>/k3s-*/charts/ on the first run or after a bump.
set -euo pipefail

if [ -z "${INFRA_ROOT:-}" ]; then
    INFRA_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
    export INFRA_ROOT
fi
source "$INFRA_ROOT/scripts/common.sh"

usage() {
    echo "Usage: $(basename "$0") <target>"
    echo
    echo "Checks (target-dependent):"
    echo "  - every file in targets/<target>/config_template/ exists in config/<target>/"
    echo "    (same relative path) and contains no template placeholders"
    echo "  - values.yaml: key completeness vs the template (missing and extra keys)"
    echo "    and placeholder values"
    echo "  - compose.env: key completeness vs the template (missing and extra keys)"
    echo "    and placeholder values"
    echo "  - helm lint + helm template of each k3s chart (targets/<target>/k3s-base,"
    echo "    k3s-apps, k3s-edge), rejecting '<no value>' renders"
    echo "  - every HelmChart repo is in the approved chart allowlist"
    echo "  - local Traefik plugin copies under files/ match their plugins/ sources"
    echo "  - EDGE_ROUTES drives the edge Certificate, IngressRoutes and ExternalName"
    echo "    aliases; Traefik is namespaced to edge with no ClusterRole"
    echo "  - compose mounts under ../../../config/ point at existing files"
    echo "  - raw image refs are exact-tagged (or allowlisted) and digest-pinned"
    echo "  - on the target machine: the generated Compose machine-fact .env is"
    echo "    present, mode 0600, and matches this host's uid/docker gid"
    echo "  - on srv0: the runtime state tree exists and the cluster is reachable"
    exit 1
}

_err() { echo "validate: $*" >&2; }

# check_yaml_vars <template> <config> — VARS completeness + placeholders, key names only.
check_yaml_vars() {
    local template="$1" config_file="$2"
    local ok=1

    local missing extra
    missing=$(comm -23 \
        <(yq '. | keys | .[]' "$template" | sort) \
        <(yq '. | keys | .[]' "$config_file" | sort))
    if [ -n "$missing" ]; then
        _err "ERROR: $config_file is missing required variables:"
        awk '{print "  " $0}' <<<"$missing" >&2
        ok=0
    fi

    extra=$(comm -13 \
        <(yq '. | keys | .[]' "$template" | sort) \
        <(yq '. | keys | .[]' "$config_file" | sort))
    if [ -n "$extra" ]; then
        _err "ERROR: $config_file has variables absent from the template (dead or renamed):"
        awk '{print "  " $0}' <<<"$extra" >&2
        ok=0
    fi

    local placeholders
    placeholders=$(yq \
        'to_entries[] | select((.value | type) == "!!str") |
         select((.value | trim) == "change_me" or (.value | trim) == "changeme" or
                (.value | trim) == "abc" or (.value | trim) == "REPLACE_ME" or
                (.value | trim | test("^<.*>$"))) | .key' \
        "$config_file")
    if [ -n "$placeholders" ]; then
        _err "ERROR: $config_file: these variables have placeholder values:"
        awk '{print "  " $0}' <<<"$placeholders" >&2
        ok=0
    fi

    # Nested/block-scalar placeholders (JWKS PEM, Authelia users DB, mosquitto
    # credentials, ...): scan every string scalar under each key, so an
    # unfilled block scalar is caught even though its trim() is not an exact
    # placeholder match. Key names only are printed.
    local k nested=""
    while IFS= read -r k; do
        [ -n "$k" ] || continue
        if KEY="$k" yq -e \
            '.[strenv(KEY)] | .. | select(tag == "!!str") |
             select(test("change_me|changeme|REPLACE_ME|<[A-Za-z0-9 _./-]+>|p=abc"))' \
            "$config_file" >/dev/null 2>&1; then
            nested+="$k"$'\n'
        fi
    done < <(yq '. | keys | .[]' "$config_file")
    if [ -n "$nested" ]; then
        _err "ERROR: $config_file: these variables have placeholder values:"
        awk 'NF {print "  " $0}' <<<"$nested" >&2
        ok=0
    fi
    [ "$ok" = 1 ]
}

# check_env_vars <template> <config> — dotenv completeness + placeholders, key names only.
check_env_vars() {
    local template="$1" config_file="$2"
    local ok=1

    local missing extra
    missing=$(comm -23 \
        <(grep -oE '^[A-Z_][A-Z_0-9]*=' "$template" | tr -d '=' | sort) \
        <(grep -oE '^[A-Z_][A-Z_0-9]*=' "$config_file" | tr -d '=' | sort))
    if [ -n "$missing" ]; then
        _err "ERROR: $config_file is missing required variables:"
        awk '{print "  " $0}' <<<"$missing" >&2
        ok=0
    fi

    extra=$(comm -13 \
        <(grep -oE '^[A-Z_][A-Z_0-9]*=' "$template" | tr -d '=' | sort) \
        <(grep -oE '^[A-Z_][A-Z_0-9]*=' "$config_file" | tr -d '=' | sort))
    if [ -n "$extra" ]; then
        _err "ERROR: $config_file has variables absent from the template (dead or renamed):"
        awk '{print "  " $0}' <<<"$extra" >&2
        ok=0
    fi

    local placeholders
    placeholders=$(awk -F= '
        /^[A-Z_][A-Z_0-9]*=/ {
            v = substr($0, index($0, "=") + 1)
            gsub(/^[ \t"'"'"']+|[ \t"'"'"']+$/, "", v)
            sub(/[ \t]+#.*$/, "", v)
            if (v == "change_me" || v == "changeme" || v == "abc" ||
                v == "REPLACE_ME" || v ~ /^<.*>$/) print $1
        }' "$config_file")
    if [ -n "$placeholders" ]; then
        _err "ERROR: $config_file: these variables have placeholder values:"
        awk '{print "  " $0}' <<<"$placeholders" >&2
        ok=0
    fi
    [ "$ok" = 1 ]
}

# check_config_files <template_dir> <config_dir> — every template file needs a
# filled counterpart; placeholder scan for non-values/non-env files.
check_config_files() {
    local template_dir="$1" config_dir="$2"
    local ok=1

    if [ ! -d "$config_dir" ]; then
        _err "ERROR: $config_dir not found — create it from the template:"
        _err "  cp -r $template_dir $config_dir   (then fill in the real values)"
        return 1
    fi

    while IFS= read -r tfile; do
        rel="${tfile#"$template_dir"/}"
        cfile="$config_dir/$rel"
        if [ ! -f "$cfile" ]; then
            _err "ERROR: missing config file: $cfile (template: $template_dir/$rel)"
            ok=0
            continue
        fi
        case "$rel" in
            values.yaml) check_yaml_vars "$tfile" "$cfile" || ok=0 ;;
            compose.env) check_env_vars "$tfile" "$cfile" || ok=0 ;;
            *)
                if grep -qE 'change_me|changeme|REPLACE_ME|<[A-Za-z0-9 _./-]+>' "$cfile"; then
                    _err "ERROR: $cfile still contains template placeholders"
                    ok=0
                fi
                ;;
        esac
    done < <(find "$template_dir" -type f | sort)
    [ "$ok" = 1 ]
}

# check_compose_mounts <target_dir> — config/ mounts referenced by the compose
# files must point at existing files.
check_compose_mounts() {
    local target_dir="$1"
    local ok=1

    local f
    for f in "$target_dir/compose/compose.yaml" "$target_dir/compose/compose.private.yaml"; do
        [ -f "$f" ] || continue
        while read -r src; do
            [ -f "$target_dir/compose/$src" ] || {
                _err "ERROR: compose mount points at a missing file: $src"
                ok=0
            }
        done < <(sed -n 's/^[[:space:]]*-[[:space:]]*\(\.\.\/\.\.\/\.\.\/config\/[A-Za-z0-9_.\/-]*\).*/\1/p' "$f")
    done
    [ "$ok" = 1 ]
}

# check_edge_rbac <rendered> — Traefik is namespaced to edge. There must be no
# Traefik ClusterRole/ClusterRoleBinding, the chart must create Role/
# RoleBinding/SA/DaemonSet in edge, the CRD/Ingress providers must be scoped to
# edge, and no application Secret may be rendered in edge. Key names only.
check_edge_rbac() {
    local rendered="$1" ok=1

    local cr cb
    cr=$(yq -N 'select(.kind == "ClusterRole" and (.metadata.name | test("traefik"))) | .metadata.name' <<<"$rendered")
    if [ -n "$cr" ]; then
        _err "ERROR: Traefik ClusterRole rendered (must be namespaced to edge):"
        awk 'NF {print "  " $0}' <<<"$cr" >&2
        ok=0
    fi
    cb=$(yq -N 'select(.kind == "ClusterRoleBinding" and ((.metadata.name | test("traefik")) or ([.subjects[]? | select(.namespace == "edge" and .name == "traefik")] | length > 0))) | .metadata.name' <<<"$rendered")
    if [ -n "$cb" ]; then
        _err "ERROR: Traefik ClusterRoleBinding rendered (must be namespaced to edge):"
        awk 'NF {print "  " $0}' <<<"$cb" >&2
        ok=0
    fi

    local kind name
    for kind_name in         'Role|traefik'         'RoleBinding|traefik'         'ServiceAccount|traefik'         'DaemonSet|traefik'; do
        kind="${kind_name%%|*}"
        name="${kind_name#*|}"
        if ! yq -N "select(.kind == \"$kind\" and .metadata.namespace == \"edge\" and .metadata.name == \"$name\") | .metadata.name" <<<"$rendered" | grep -qx "$name"; then
            _err "ERROR: edge/$name $kind is missing"
            ok=0
        fi
    done

    # The only Secret in edge should be the runtime edge-tls/cert-manager
    # material, not an application Secret. The chart renders no Secret in edge.
    local edge_secrets
    edge_secrets=$(yq -N 'select(.kind == "Secret" and .metadata.namespace == "edge") | .metadata.name' <<<"$rendered" | awk 'NF')
    if [ -n "$edge_secrets" ]; then
        _err "ERROR: unexpected Secret rendered in edge:"
        awk 'NF {print "  " $0}' <<<"$edge_secrets" >&2
        ok=0
    fi

    # The provider watches must be edge-only, with cluster-scope resources
    # disabled. Gateway provider is gone.
    local args
    args=$(yq -N 'select(.kind == "DaemonSet" and .metadata.namespace == "edge") |
        .spec.template.spec.containers[]?.args[]?' <<<"$rendered" | awk 'NF')
    for want in         '--providers.kubernetescrd.namespaces=edge'         '--providers.kubernetesingress.namespaces=edge'         '--providers.kubernetescrd.disableClusterScopeResources=true'         '--providers.kubernetesingress.disableClusterScopeResources=true'         '--providers.kubernetescrd.allowExternalNameServices=true'; do
        if ! grep -qxF -- "$want" <<<"$args"; then
            _err "ERROR: Traefik is missing provider arg: $want"
            ok=0
        fi
    done
    if grep -q -- '--providers.kubernetesgateway' <<<"$args"; then
        _err "ERROR: Traefik still enables the Kubernetes Gateway provider"
        ok=0
    fi

    # The Traefik HelmChart CRs are self-managed, pinned, target edge, and keep
    # the CRDs on uninstall. The old k3s HelmChartConfig must be gone.
    if yq -N 'select(.kind == "HelmChartConfig" and .metadata.name == "traefik") | .metadata.name' <<<"$rendered" | grep -qx traefik; then
        _err "ERROR: legacy Traefik HelmChartConfig rendered"
        ok=0
    fi
    local chart_target
    chart_target=$(yq -N 'select(.kind == "HelmChart" and .metadata.name == "traefik") | .spec.targetNamespace' <<<"$rendered")
    if [ "$chart_target" != "edge" ]; then
        _err "ERROR: Traefik HelmChart targetNamespace is '$chart_target' (expected edge)"
        ok=0
    fi
    if yq -N 'select(.kind == "HelmChart" and .metadata.name == "traefik-crds") | .metadata.name' <<<"$rendered" | grep -qx traefik-crds; then
        _err "ERROR: traefik-crds HelmChart CR rendered (the upstream Traefik chart owns its CRDs)"
        ok=0
    fi
    # The repo keeps no vendored Traefik CRD copy: the upstream chart's crds/
    # installs them, and scripts/apply-traefik-crds.sh updates them on a chart
    # bump. Other CRD templates (system-upgrade-controller) are unrelated.
    if [ -d "$INFRA_ROOT/targets/$TARGET/k3s-base/crds" ]; then
        _err "ERROR: vendored CRDs under targets/$TARGET/k3s-base/crds are not allowed"
        ok=0
    fi
    local crd_script="$INFRA_ROOT/scripts/apply-traefik-crds.sh"
    if [ ! -x "$crd_script" ]; then
        _err "ERROR: scripts/apply-traefik-crds.sh is missing or not executable"
        ok=0
    fi
    local traefik_values
    traefik_values=$(yq -N 'select(.kind == "HelmChart" and .metadata.name == "traefik") | .spec.valuesContent' <<<"$rendered")
    if grep -q 'namespaceOverride' <<<"$traefik_values"; then
        _err "ERROR: Traefik HelmChart still uses namespaceOverride (self-managed target should be edge)"
        ok=0
    fi
    if ! grep -q 'namespaced: true' <<<"$traefik_values"; then
        _err "ERROR: Traefik HelmChart does not enable namespaced RBAC"
        ok=0
    fi
    if ! grep -q 'kubernetesGateway:' <<<"$traefik_values" || ! grep -q 'enabled: false' <<<"$traefik_values"; then
        : # detailed Gateway check is done via the rendered DaemonSet args
    fi

    [ "$ok" = 1 ]
}

# check_psa_namespaces <rendered> — the PSA split is explicit: platform and
# apps-privileged are the workload exceptions, edge needs privileged for
# Traefik hostPorts, system-upgrade needs it for upgrade jobs, and base/apps
# keep the restricted audit/warn surface. Enforce on base/apps is checked after
# the migration step flips it (see the release commit).
check_psa_namespaces() {
    local rendered="$1" ok=1 name enforce warn audit
    while IFS=$'\t' read -r name enforce warn audit; do
        case "$name" in
            platform | apps-privileged | edge | system-upgrade)
                if [ "$enforce" != "privileged" ]; then
                    _err "ERROR: $name PSA enforce is '$enforce' (expected privileged)"
                    ok=0
                fi
                ;;
            base | apps)
                if [ "$enforce" != "baseline" ]; then
                    _err "ERROR: $name PSA enforce is '$enforce' (expected baseline)"
                    ok=0
                fi
                if [ "$audit" != "restricted" ] || [ "$warn" != "restricted" ]; then
                    _err "ERROR: $name PSA audit/warn must be restricted (got audit=$audit warn=$warn)"
                    ok=0
                fi
                ;;
        esac
    done < <(yq -N -o=json 'select(.kind == "Namespace") |
        [.metadata.name,
         (.metadata.labels["pod-security.kubernetes.io/enforce"] // ""),
         (.metadata.labels["pod-security.kubernetes.io/warn"] // ""),
         (.metadata.labels["pod-security.kubernetes.io/audit"] // "")]' <<<"$rendered" |
        jq -r '.[] | @tsv' 2>/dev/null)
    [ "$ok" = 1 ]
}

# check_helm <target_dir> — lint + template render of each k3s chart
# (targets/<t>/k3s-base → namespace/release base, k3s-apps → apps,
# k3s-edge → edge).
# check_template_values <template> <target_dir> — every top-level config key
# must be referenced by .Values.KEY in the target charts/compose/scripts, or be
# explicitly allowlisted for manual/script-only values.
check_template_values() {
    local template="$1" target_dir="$2" ok=1 key
    local allowlist=(HA_MQTT_PASSWORD d4ta)
    while IFS= read -r key; do
        [ -n "$key" ] || continue
        case " ${allowlist[*]} " in
            *" $key "*) continue ;;
        esac
        if ! grep -Rqs -- "\.Values\.$key\b" \
            "$target_dir/k3s-base" "$target_dir/k3s-apps" "$target_dir/k3s-edge" "$target_dir/k3s-common" \
            "$target_dir/compose" "$INFRA_ROOT/scripts" 2>/dev/null; then
            _err "ERROR: config template key '$key' is not referenced by .Values.$key (dead or script-only?)"
            ok=0
        fi
    done < <(yq '. | keys | .[]' "$template")
    [ "$ok" = 1 ]
}

# check_rendered_paths <rendered> <config> — path values must actually drive
# the PVs they claim to control.
check_rendered_paths() {
    local rendered="$1" config_file="$2" ok=1
    local pv key want got
    while IFS='|' read -r pv key; do
        want=$(yq -r ".$key // \"\"" "$config_file")
        # Empty means "derive from MAIN_PARENT_DIR" in the chart helpers; the
        # rendered path is still checked by the template tests.
        if [ -z "$want" ] || [ "$want" = "null" ]; then
            continue
        fi
        got=$(yq -N "select(.kind == \"PersistentVolume\" and .metadata.name == \"$pv\") | .spec.local.path" <<<"$rendered" | head -1)
        if [ "$got" != "$want" ]; then
            _err "ERROR: rendered PV $pv path does not match $key"
            ok=0
        fi
    done <<'EOF'
hostpath-main-node-media-pv|MEDIA_DIR_PATH
hostpath-main-node-d4ta-watxt-pv|D4TA_WATXT_DATA_PATH
d4ta-config-pv|D4TA_CONFIG_PATH
d4ta-ledger-pv|D4TA_LEDGER_PATH
external-exposed-node-syslog-pv|JOURNAL_DIR
EOF
    [ "$ok" = 1 ]
}

# check_san_routes <rendered> [config] — the certificate, IngressRoutes and
# ExternalName aliases must all derive from the single EDGE_ROUTES map.
# Public routes attach websecure-proxy; private routes stay off it and carry
# private-access. Also checks the edge namespace, D4TA host consistency, and
# rejects the old broad 10.42/10.43 app egress.
check_san_routes() {
    local rendered="$1" config_file="${2:-}" ok=1
    local map_file domain cert hosts routes
    local missing stale route_host

    if [ -z "$config_file" ] || [ ! -f "$config_file" ]; then
        _err "ERROR: config values file is required for edge route validation"
        return 1
    fi
    domain=$(yq -r '.SERVICES_DOMAIN // ""' "$config_file")
    if [ -z "$domain" ] || [ "$domain" = "null" ]; then
        _err "ERROR: SERVICES_DOMAIN missing from $config_file"
        return 1
    fi
    map_file="$INFRA_ROOT/targets/$TARGET/k3s-edge/values.yaml"
    if ! yq -e '.EDGE_ROUTES' "$map_file" >/dev/null 2>&1; then
        _err "ERROR: EDGE_ROUTES missing from $map_file"
        return 1
    fi

    cert=$(yq -N 'select(.kind == "Certificate" and .metadata.name == "edge-tls" and .metadata.namespace == "edge") | .spec.dnsNames[]' <<<"$rendered" | sort -u)
    if [ -z "$cert" ]; then
        _err "ERROR: edge/edge-tls Certificate is missing"
        ok=0
    fi
    hosts=$(yq -r '.EDGE_ROUTES | keys[]' "$map_file" | sed "s/\$/.$domain/" | sort -u)
    missing=$(comm -23 <(printf '%s\n' "$hosts") <(printf '%s\n' "$cert"))
    if [ -n "$missing" ]; then
        _err "ERROR: EDGE_ROUTES hosts missing from edge-tls:"
        awk 'NF {print "  " $0}' <<<"$missing" >&2
        ok=0
    fi
    stale=$(comm -13 <(printf '%s\n' "$hosts") <(printf '%s\n' "$cert"))
    if [ -n "$stale" ]; then
        _err "WARNING: edge-tls names without an EDGE_ROUTES entry:"
        awk 'NF {print "  " $0}' <<<"$stale" >&2
    fi

    if yq -N 'select(.kind == "HTTPRoute" or .kind == "Gateway" or .kind == "ReferenceGrant") | .kind' <<<"$rendered" | grep -q .; then
        _err "ERROR: Gateway API objects still rendered (expected IngressRoute only):"
        yq -N 'select(.kind == "HTTPRoute" or .kind == "Gateway" or .kind == "ReferenceGrant") | .kind' <<<"$rendered" | sort -u >&2
        ok=0
    fi

    routes=$(yq -o=json -N 'select(.kind == "IngressRoute")' <<<"$rendered" |
        jq -r '.spec.routes[]? | .match' 2>/dev/null |
        sed -n 's/.*Host(`\([^`]*\)`.*/\1/p' | sort -u)
    missing=$(comm -23 <(printf '%s\n' "$routes") <(printf '%s\n' "$cert"))
    if [ -n "$missing" ]; then
        _err "ERROR: IngressRoute hosts missing from edge-tls:"
        awk 'NF {print "  " $0}' <<<"$missing" >&2
        ok=0
    fi
    stale=$(comm -13 <(printf '%s\n' "$routes") <(printf '%s\n' "$cert"))
    if [ -n "$stale" ]; then
        _err "WARNING: edge-tls names without an IngressRoute (vps0-owned or stale):"
        awk 'NF {print "  " $0}' <<<"$stale" >&2
    fi

    local bootstrap
    bootstrap=$(yq -r '.BOOTSTRAP_PRIVATE_APPS // "false"' "$config_file" 2>/dev/null || true)
    if [ -z "$bootstrap" ] || [ "$bootstrap" = "null" ]; then
        bootstrap=$(yq -r '.BOOTSTRAP_PRIVATE_APPS // "false"' "$map_file" 2>/dev/null || echo false)
    fi

    # Per-route listener/middleware checks, keyed by the route host label.
    while IFS=$'\t' read -r name host eps tls mws; do
        [ -n "$host" ] || continue
        route_host=${host%."$domain"}
        if [ "$tls" != "edge-tls" ]; then
            _err "ERROR: route $name ($host) does not use edge-tls"
            ok=0
        fi
        local exposure bootstrap_route
        exposure=$(h="$route_host" yq -r '.EDGE_ROUTES[env(h)].exposure // ""' "$map_file")
        bootstrap_route=$(h="$route_host" yq -r '.EDGE_ROUTES[env(h)].bootstrapPrivate // false' "$map_file")
        if [ -z "$exposure" ]; then
            _err "ERROR: route $name host $host is not in EDGE_ROUTES"
            ok=0
            continue
        fi
        if [ "$exposure" = "private" ]; then
            if grep -q 'websecure-proxy' <<<"$eps"; then
                _err "ERROR: private route $name ($host) is attached to websecure-proxy"
                ok=0
            fi
            if ! grep -q 'private-access' <<<"$mws"; then
                _err "ERROR: private route $name ($host) is missing private-access"
                ok=0
            fi
        elif [ "$exposure" = "public" ]; then
            if ! grep -q 'websecure-proxy' <<<"$eps"; then
                if [ "$bootstrap" != "true" ] || [ "$bootstrap_route" != "true" ]; then
                    _err "ERROR: public route $name ($host) is missing websecure-proxy"
                    ok=0
                fi
            fi
        else
            _err "ERROR: route $name has invalid exposure '$exposure'"
            ok=0
        fi
    done < <(yq -o=json -N 'select(.kind == "IngressRoute")' <<<"$rendered" |
        jq -r '.metadata.name as $n |
            ([.metadata.namespace] | join("")) as $ns |
            ([.spec.entryPoints[]?] | join(",")) as $eps |
            (.spec.tls.secretName // "") as $tls |
            .spec.routes[]? as $r |
            [$n, ($r.match | capture("Host\\(`(?<h>[^`]+)`\\)").h), $eps, $tls,
             ([$r.middlewares[]?.name] | unique | join(","))] | @tsv' 2>/dev/null)

    # Every route must be in edge and every middleware must exist there.
    local bad_ns bad_mw
    bad_ns=$(yq -N 'select(.kind == "IngressRoute" and .metadata.namespace != "edge") | .metadata.name' <<<"$rendered")
    if [ -n "$bad_ns" ]; then
        _err "ERROR: IngressRoute outside edge:"
        awk 'NF {print "  " $0}' <<<"$bad_ns" >&2
        ok=0
    fi
    bad_mw=$(yq -o=json -N 'select(.kind == "IngressRoute")' <<<"$rendered" |
        jq -r '.spec.routes[]?.middlewares[]?.name' 2>/dev/null | sort -u)
    while IFS= read -r mw; do
        [ -n "$mw" ] || continue
        if ! mw="$mw" yq -N 'select(.kind == "Middleware" and .metadata.namespace == "edge" and .metadata.name == env(mw)) | .metadata.name' <<<"$rendered" | grep -qx "$mw"; then
            _err "ERROR: route middleware edge/$mw is missing"
            ok=0
        fi
    done <<<"$bad_mw"
    if ! yq -N 'select(.kind == "Middleware" and .metadata.namespace == "edge" and .metadata.name == "private-access") | .metadata.name' <<<"$rendered" | grep -qx private-access; then
        _err "ERROR: edge/private-access middleware is missing"
        ok=0
    fi

    # ExternalName aliases are generated from the same map; every referenced
    # upstream must have an alias with the expected name/type/port.
    local ns name port alias got_type got_ext got_ports
    while IFS=$'\t' read -r ns name port; do
        [ -n "$name" ] || continue
        alias="${ns}-${name}"
        got_type=$(n="$alias" yq -N 'select(.kind == "Service" and .metadata.namespace == "edge" and .metadata.name == env(n)) | .spec.type' <<<"$rendered")
        got_ext=$(n="$alias" yq -N 'select(.kind == "Service" and .metadata.namespace == "edge" and .metadata.name == env(n)) | .spec.externalName' <<<"$rendered")
        got_ports=$(n="$alias" yq -N 'select(.kind == "Service" and .metadata.namespace == "edge" and .metadata.name == env(n)) | .spec.ports[]?.port' <<<"$rendered" | sort -n | paste -sd, -)
        if [ "$got_type" != "ExternalName" ] || [ "$got_ext" != "$name.$ns.svc.cluster.local" ] || ! grep -qx "$port" <<<"${got_ports//,/ }"; then
            _err "ERROR: edge alias $alias is invalid (type=$got_type externalName=$got_ext ports=$got_ports; expected $name.$ns.svc.cluster.local:$port)"
            ok=0
        fi
    done < <(yq -o=json '.EDGE_ROUTES' "$map_file" |
        jq -r 'to_entries[] | .value as $r |
            ([$r.service?] + [($r.rules // [])[]?.service?])[] |
            select(. != null) | [.namespace, .name, (.port|tostring)] | @tsv' | sort -u)

    # Every IngressRoute service reference must resolve to an edge alias (or
    # the Traefik-internal api@internal service).
    local svc_name svc_port
    while IFS=$'\t' read -r svc_name svc_port; do
        [ -n "$svc_name" ] || continue
        [ "$svc_name" = "api@internal" ] && continue
        if ! n="$svc_name" yq -N 'select(.kind == "Service" and .metadata.namespace == "edge" and .metadata.name == env(n)) | .metadata.name' <<<"$rendered" | grep -qx "$svc_name"; then
            _err "ERROR: IngressRoute service edge/$svc_name is missing"
            ok=0
        fi
    done < <(yq -o=json -N 'select(.kind == "IngressRoute")' <<<"$rendered" |
        jq -r '.spec.routes[]?.services[]? | [.name, (.port // "" | tostring)] | @tsv' 2>/dev/null | sort -u)

    # D4TA keeps ingress.host for PUBLIC_URL; the edge route still owns the
    # host. Fail if the chart input drifts from EDGE_ROUTES.data.
    local d4ta_host
    d4ta_host=$(yq -r '.d4ta.ingress.host // ""' "$config_file")
    if [ -n "$d4ta_host" ] && [ "$d4ta_host" != "data.$domain" ]; then
        _err "ERROR: d4ta.ingress.host '$d4ta_host' does not match EDGE_ROUTES.data (data.$domain)"
        ok=0
    fi

    local broad ns
    for ns in apps apps-privileged; do
        broad=$(yq -N "select(.kind == \"NetworkPolicy\" and .metadata.namespace == \"$ns\") |
            .spec.egress[]?.to[]?.ipBlock.cidr |
            select(. == \"10.42.0.0/16\" or . == \"10.43.0.0/16\")" <<<"$rendered")
        if [ -n "$broad" ]; then
            _err "ERROR: $ns namespace still has broad cluster egress (remove 10.42/10.43 ipBlocks):"
            awk 'NF {print "  " $0}' <<<"$broad" >&2
            ok=0
        fi
    done

    [ "$ok" = 1 ]
}

# check_global_config — cross-file/format checks that don't render a chart.
check_global_config() {
    local ok=1
    local srv_domain srv_email vps_base vps_cloud vps_email profiles
    srv_domain="$(config_yaml srv0 .SERVICES_DOMAIN || true)"
    srv_email="$(config_yaml srv0 .DOMAIN_OWNER_EMAIL || true)"
    vps_base="$(config_env vps0 BASE_SERVICES_DOMAIN || true)"
    vps_cloud="$(config_env vps0 CLOUD_SERVICES_DOMAIN || true)"
    vps_email="$(config_env vps0 DOMAIN_OWNER_EMAIL || true)"

    if [ -n "$srv_email" ] && [ -n "$vps_email" ] && [ "$srv_email" != "$vps_email" ]; then
        _err "ERROR: DOMAIN_OWNER_EMAIL differs between config/srv0/values.yaml and config/vps0/compose.env"
        ok=0
    fi
    if [ -n "$srv_domain" ] && [ -n "$vps_base" ] && [[ "$srv_domain" != *".$vps_base" ]]; then
        _err "WARNING: SERVICES_DOMAIN '$srv_domain' does not end in BASE_SERVICES_DOMAIN '$vps_base'"
    fi
    if [ -n "$vps_cloud" ] && [ -n "$vps_base" ] && [[ "$vps_cloud" != *".$vps_base" ]]; then
        _err "WARNING: CLOUD_SERVICES_DOMAIN '$vps_cloud' does not end in BASE_SERVICES_DOMAIN '$vps_base'"
    fi

    if [ "$TARGET" = "vps0" ]; then
        profiles="$(config_env vps0 COMPOSE_PROFILES || true)"
        case ",${profiles// /,}," in
            *,d4ta-agent,*)
                if [ ! -s "$INFRA_ROOT/config/vps0/d4ta-agent/agent.json" ]; then
                    _err "ERROR: COMPOSE_PROFILES enables d4ta-agent but config/vps0/d4ta-agent/agent.json is missing"
                    ok=0
                elif grep -q '<[A-Za-z]' "$INFRA_ROOT/config/vps0/d4ta-agent/agent.json"; then
                    _err "ERROR: config/vps0/d4ta-agent/agent.json still contains template placeholders"
                    ok=0
                fi
                ;;
        esac
    fi
    [ "$ok" = 1 ]
}

# check_cluster_hardware — warn when a device resource the fixed srv0 hardware
# profile expects is not advertised by a Ready node. Runs only where kubectl can
# reach the cluster (srv0's kubeconfig is root-only).
check_cluster_hardware() {
    local node res val check
    command -v kubectl >/dev/null 2>&1 || return 0
    kubectl get node srv0 >/dev/null 2>&1 || return 0

    local checks=("srv0 amd-igpu" "srv0 vaapi" "srv0 conbee")
    for check in "${checks[@]}"; do
        node=${check%% *}
        res=${check#* }
        val=$(kubectl get node "$node" -o json 2>/dev/null | yq -r ".status.allocatable[\"infra.local/$res\"] // \"0\"" 2>/dev/null || echo 0)
        if [ -z "$val" ] || [ "$val" = "0" ] || [ "$val" = "null" ]; then
            _err "WARNING: expected infra.local/$res on $node, but it is not advertised"
        fi
    done
}

# check_released_pvs — a Released nfs-apps/local-apps PV still points at a
# directory that a recreated claim could reuse. Flag it for manual cleanup.
check_released_pvs() {
    command -v kubectl >/dev/null 2>&1 || return 0
    kubectl get node srv0 >/dev/null 2>&1 || return 0

    local released
    released=$(kubectl get pv -o json 2>/dev/null | jq -r '.items[] | select((.spec.storageClassName == "nfs-apps" or .spec.storageClassName == "local-apps") and .status.phase == "Released") | .metadata.name')
    [ -z "$released" ] || _err "WARNING: Released nfs-apps/local-apps PVs remain: $released"
}

# check_resource_tiers <target_dir> — container resources come from the
# infra.resources ladder, never from raw keys. The tiers (and the 4x memory
# rule) are documented in AGENTS.md and docs/platform.md; the model/cache exception passes explicit
# memRequest/memLimit arguments to the helper instead of YAML keys, so any
# literal memory:/cpu: value in a template is drift.
check_resource_tiers() {
    local target_dir="$1"
    local hits
    hits=$(grep -rnE '^[[:space:]]+(memory|cpu):[[:space:]]*[^[:space:]]' \
        "$target_dir"/k3s-base/templates/*.yaml \
        "$target_dir"/k3s-apps/templates/*.yaml \
        "$target_dir"/k3s-edge/templates/*.yaml 2>/dev/null || true)
    if [ -n "$hits" ]; then
        _err "ERROR: raw memory/cpu values in templates — use include \"infra.resources\" (AGENTS.md / docs/platform.md: Resource sizing)"
        printf '%s\n' "$hits" >&2
        return 1
    fi
    return 0
}

# check_pod_security <rendered> — native app workloads carry the baseline
# container hardening: no privilege escalation, all capabilities dropped, and
# RuntimeDefault seccomp at pod or container level. HelmChart CRs are rendered
# by their operators, not by `helm template`, so this check covers the
# templates this repo owns; the chart values are checked separately below.
check_pod_security() {
    local rendered="$1" ok=1
    local warn name cname ape drop sec automount

    warn=$(yq -N 'select(.kind == "Namespace" and .metadata.name == "apps") |
        .metadata.labels["pod-security.kubernetes.io/warn"]' <<<"$rendered" | head -1)
    if [ "$warn" != "restricted" ]; then
        _err "ERROR: apps namespace pod-security warn is '$warn', expected restricted"
        ok=0
    fi

    while IFS=$'\t' read -r name automount; do
        [ -n "$name" ] || continue
        case "$name" in
            logtfy) ;; # dedicated SA: the pod reads pod logs through the API
            d4ta-flow) ;; # dedicated SA: backup tasks use pods/exec
            *)
                if [ "$automount" != "false" ]; then
                    _err "ERROR: native app workload $name does not disable service-account token automount"
                    ok=0
                fi
                ;;
        esac
    done < <(yq -N -o=json 'select((.kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet") and
        .metadata.namespace == "apps") |
        {"name": .metadata.name, "automount": (.spec.template.spec.automountServiceAccountToken != false)}' \
        <<<"$rendered" 2>/dev/null | jq -r 'select(.name != null) | [.name, (.automount | tostring)] | @tsv' 2>/dev/null || true)

    # shellcheck disable=SC2016  # $n/$p are yq variables, not shell ones
    while IFS=$'\t' read -r name cname ape drop sec; do
        [ -n "$name" ] || continue
        [ "$ape" = "true" ] || {
            _err "ERROR: $name container $cname allows privilege escalation"
            ok=0
        }
        [ "$drop" = "true" ] || {
            _err "ERROR: $name container $cname does not drop ALL capabilities"
            ok=0
        }
        [ "$sec" = "true" ] || {
            _err "ERROR: $name container $cname has no RuntimeDefault seccomp profile"
            ok=0
        }
    done < <(yq -N -o=json 'select((.kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet") and
        .metadata.namespace == "apps") |
        .metadata.name as $n | .spec.template.spec as $p |
        $p.containers[] |
        {"name": $n, "cname": .name,
         "ape": (.securityContext.allowPrivilegeEscalation == false),
         "drop": ((.securityContext.capabilities.drop // []) | index("ALL") != null),
         "sec": ((.securityContext.seccompProfile.type // "") == "RuntimeDefault" or
                 ($p.securityContext.seccompProfile.type // "") == "RuntimeDefault")}' \
        <<<"$rendered" 2>/dev/null | jq -r 'select(.name != null) |
        [.name, .cname, (.ape|tostring), (.drop|tostring), (.sec|tostring)] | @tsv' 2>/dev/null || true)

    # shellcheck disable=SC2016  # $n/$p are yq variables, not shell ones
    while IFS=$'\t' read -r name cname ape drop sec; do
        [ -n "$name" ] || continue
        [ "$ape" = "true" ] || {
            _err "ERROR: $name init container $cname allows privilege escalation"
            ok=0
        }
        [ "$drop" = "true" ] || {
            _err "ERROR: $name init container $cname does not drop ALL capabilities"
            ok=0
        }
        [ "$sec" = "true" ] || {
            _err "ERROR: $name init container $cname has no RuntimeDefault seccomp profile"
            ok=0
        }
    done < <(yq -N -o=json 'select((.kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet") and
        .metadata.namespace == "apps") |
        .metadata.name as $n | .spec.template.spec as $p |
        ($p.initContainers // [])[] |
        {"name": $n, "cname": .name,
         "ape": (.securityContext.allowPrivilegeEscalation == false),
         "drop": ((.securityContext.capabilities.drop // []) | index("ALL") != null),
         "sec": ((.securityContext.seccompProfile.type // "") == "RuntimeDefault" or
                 ($p.securityContext.seccompProfile.type // "") == "RuntimeDefault")}' \
        <<<"$rendered" 2>/dev/null | jq -r 'select(.name != null) |
        [.name, .cname, (.ape|tostring), (.drop|tostring), (.sec|tostring)] | @tsv' 2>/dev/null || true)

    # The egress proxy has two phases. In log-only mode every app may use the
    # proxy and direct egress remains as a fallback. In enforce mode only opted-in
    # pods can reach the proxy and their direct 80/443 allowance is removed.
    local proxy_policy internet_exclusion ha_exclusion mode proxy_config
    proxy_policy=$(yq -N 'select(.kind == "NetworkPolicy" and .metadata.namespace == "apps" and
        .metadata.name == "allow-egress-proxy") | .metadata.name' <<<"$rendered" | head -1)
    if [ "$proxy_policy" != "allow-egress-proxy" ]; then
        _err "ERROR: apps/allow-egress-proxy NetworkPolicy is missing"
        ok=0
    fi

    local proxy_cm broad_cm proxy_ports
    proxy_cm=$(yq -N 'select(.kind == "ConfigMap" and .metadata.namespace == "apps" and
        .metadata.name == "egress-proxy-env") | .metadata.name' <<<"$rendered" | head -1)
    broad_cm=$(yq -N 'select(.kind == "ConfigMap" and .metadata.namespace == "apps" and
        .metadata.name == "egress-proxy-broad-env") | .metadata.name' <<<"$rendered" | head -1)
    if [ "$proxy_cm" != "egress-proxy-env" ] || [ "$broad_cm" != "egress-proxy-broad-env" ]; then
        _err "ERROR: strict/broad egress-proxy env ConfigMaps are missing"
        ok=0
    fi

    proxy_ports=$(yq -N -o=json 'select(.kind == "Service" and .metadata.name == "egress-proxy")' \
        <<<"$rendered" | jq -r '[.spec.ports[]?.port] | sort | join(",")' | head -1)
    if [ "$proxy_ports" != "3128,3129" ]; then
        _err "ERROR: egress-proxy Service ports are '$proxy_ports' (expected 3128,3129)"
        ok=0
    fi

    mode=$(yq -r '.EGRESS_PROXY_MODE // "log-only"' \
        "$INFRA_ROOT/targets/$TARGET/k3s-base/values.yaml" 2>/dev/null || echo log-only)
    case "$mode" in
        log-only|enforce) ;;
        *)
            _err "ERROR: EGRESS_PROXY_MODE is '$mode' (expected log-only or enforce)"
            ok=0
            ;;
    esac

    internet_exclusion=$(yq -N -o=json 'select(.kind == "NetworkPolicy" and .metadata.namespace == "apps" and
        .metadata.name == "allow-internet-egress")' <<<"$rendered" |
        jq -r '[.spec.podSelector.matchExpressions[]? |
         select(.key == "egress-proxy" and .operator == "NotIn") |
         .values[]? | tostring] | join(",")' | head -1)
    ha_exclusion=$(yq -N -o=json 'select(.kind == "NetworkPolicy" and .metadata.namespace == "apps" and
        .metadata.name == "allow-internet-egress")' <<<"$rendered" |
        jq -r '[.spec.podSelector.matchExpressions[]? |
         select(.key == "app.kubernetes.io/name" and .operator == "NotIn") |
         .values[]? | tostring] | join(",")' | head -1)
    if [ "$mode" = "enforce" ] && { [ "$internet_exclusion" != "true" ] || [ "$ha_exclusion" != "home-assistant" ]; }; then
        _err "ERROR: enforce mode requires allow-internet-egress to exclude proxied apps and Home Assistant"
        ok=0
    elif [ "$mode" = "log-only" ] && [ -n "$internet_exclusion$ha_exclusion" ]; then
        _err "ERROR: log-only mode must keep direct egress as a fallback"
        ok=0
    fi

    proxy_config=$(yq -N -o=json 'select(.kind == "ConfigMap" and .metadata.name == "egress-proxy-config")' \
        <<<"$rendered" | jq -r '.data["squid.conf"] // ""')
    if [ "$mode" = "enforce" ]; then
        if ! grep -q '^http_port 3128 name=strict' <<<"$proxy_config" ||
           ! grep -q '^http_port 3129 name=broad' <<<"$proxy_config" ||
           ! grep -q '^http_access allow broad_port' <<<"$proxy_config" ||
           ! grep -q '^http_access allow strict_port common_dst' <<<"$proxy_config" ||
           ! grep -q '^http_access deny telemetry_dst' <<<"$proxy_config"; then
            _err "ERROR: enforce mode requires strict/broad Squid listeners, allowlists and telemetry deny"
            ok=0
        fi
    elif ! grep -q '^http_access allow all' <<<"$proxy_config" ||
         ! grep -q '^http_port 3129 name=broad' <<<"$proxy_config"; then
        _err "ERROR: log-only mode requires both listeners and allow-all"
        ok=0
    fi

    if ! yq -N -o=json 'select(.kind == "NetworkPolicy" and .metadata.namespace == "apps" and
        .metadata.name == "allow-homeassistant-egress-proxy")' <<<"$rendered" |
        jq -r '[.spec.egress[]?.ports[]?.port] | sort | join(",")' | grep -qx '3128,3129'; then
        _err "ERROR: Home Assistant proxy NetworkPolicy is missing both proxy ports"
        ok=0
    fi
    if ! yq -N -o=json 'select(.kind == "NetworkPolicy" and .metadata.namespace == "apps" and
        .metadata.name == "allow-linkwarden-egress-proxy")' <<<"$rendered" |
        jq -r '[.spec.egress[]?.ports[]?.port] | sort | join(",")' | grep -qx '3128,3129'; then
        _err "ERROR: Linkwarden proxy NetworkPolicy is missing both proxy ports"
        ok=0
    fi

    # Edge rate limits are part of the hardening baseline.
    local mw
    for mw in auth-ratelimit ntfy-ratelimit admin-ratelimit; do
        if ! yq -N -o=json 'select(.kind == "Middleware" and .metadata.namespace == "edge")' \
            <<<"$rendered" | jq -r 'select(.metadata.name != null) | .metadata.name' | grep -qx "$mw"; then
            _err "ERROR: edge/$mw middleware is missing"
            ok=0
        fi
    done

    [ "$ok" = 1 ]
}

# ensure_chart_deps <chart_dir> — Helm dependencies are vendored under charts/
# (gitignored). Build them when missing or older than Chart.lock. This is the
# only step in validate.sh that may touch the network and the chart directory;
# it is a no-op after the first run or a chart bump.
ensure_chart_deps() {
    local chart_dir="$1" charts lock
    [ -f "$chart_dir/Chart.yaml" ] || return 0
    grep -q '^dependencies:' "$chart_dir/Chart.yaml" || return 0
    charts="$chart_dir/charts"
    lock="$chart_dir/Chart.lock"
    local need=0
    if ! compgen -G "$charts/*.tgz" >/dev/null 2>&1; then
        need=1
    elif [ -f "$lock" ] && [ -z "$(find "$charts" -maxdepth 1 -name '*.tgz' -newer "$lock" -print -quit 2>/dev/null)" ]; then
        need=1
    fi
    if [ "$need" = 1 ]; then
        echo "validate: building Helm chart dependencies for $(basename "$chart_dir") (first run or chart bump; needs network)" >&2
        if ! helm dependency build "$chart_dir" >/dev/null; then
            _err "ERROR: helm dependency build failed for $chart_dir"
            return 1
        fi
    fi
}

# render_app_template_crs <rendered> — render the upstream app-template
# HelmChart CRs so the route/NP/security checks cover the charts that K3s
# installs asynchronously. The outer chart only contains the HelmChart CR.
render_app_template_crs() {
    local rendered="$1"
    local tmp name chart repo version ns values
    tmp="$(umask 077; mktemp -d)"
    while IFS=$'\t' read -r name chart repo version ns; do
        [ -n "$name" ] || continue
        values="$tmp/$name-values.yaml"
        yq -r "select(.kind == \"HelmChart\" and .metadata.name == \"$name\") | .spec.valuesContent" \
            <<<"$rendered" >"$values"
        if ! helm template "$name" "$chart" --repo "$repo" --version "$version" \
            -n "$ns" -f "$values" --skip-tests; then
            rm -rf "$tmp"
            return 1
        fi
    done < <(yq -r '
        select(.kind == "HelmChart" and .spec.chart == "app-template") |
        [.metadata.name, .spec.chart, .spec.repo, .spec.version, .spec.targetNamespace] | @tsv' \
        <<<"$rendered")
    rm -rf "$tmp"
}

# render_edge_helmcharts <rendered> — render the self-managed Traefik HelmChart
# CRs so the namespaced RBAC, provider args and DaemonSet are checked as the
# cluster will actually install them.
render_edge_helmcharts() {
    local rendered="$1"
    local tmp name chart repo version ns values
    tmp="$(umask 077; mktemp -d)"
    while IFS=$'\t' read -r name chart repo version ns; do
        [ -n "$name" ] || continue
        values="$tmp/$name-values.yaml"
        yq -r "select(.kind == \"HelmChart\" and .metadata.name == \"$name\") | .spec.valuesContent" \
            <<<"$rendered" >"$values"
        if ! helm template "$name" "$chart" --repo "$repo" --version "$version" \
            -n "$ns" -f "$values" --skip-tests; then
            rm -rf "$tmp"
            return 1
        fi
    done < <(yq -r '
        select(.kind == "HelmChart" and .metadata.name == "traefik") |
        [.metadata.name, .spec.chart, .spec.repo, .spec.version, .spec.targetNamespace] | @tsv' \
        <<<"$rendered")
    rm -rf "$tmp"
}

check_helm() {
    local target_dir="$1"
    local config_file="$INFRA_ROOT/config/$TARGET/values.yaml"
    local ok=1

    local chart_dir chart ns release vars_args out all_out=""
    for chart_dir in "$target_dir"/k3s-base "$target_dir"/k3s-apps "$target_dir"/k3s-edge; do
        [ -d "$chart_dir" ] || continue
        chart="$(basename "$chart_dir")"
        ns="${chart#k3s-}"
        release="$TARGET-$ns"
        vars_args=(-f "$chart_dir/values.yaml")
        [ -f "$config_file" ] && vars_args+=(-f "$config_file")

        ensure_chart_deps "$chart_dir" || { ok=0; continue; }

        if ! helm lint "$chart_dir" "${vars_args[@]}" >/dev/null 2>&1; then
            _err "ERROR: helm lint failed ($chart)"
            ok=0
        fi

        out=$(helm template "$release" "$chart_dir" -n "$ns" \
            "${vars_args[@]}" 2>&1) || {
            _err "ERROR: helm template ($chart) failed:"
            echo "$out" >&2
            ok=0
            continue
        }
        if grep -q '<no value>' <<<"$out"; then
            _err "ERROR: helm template ($chart) rendered missing values (<no value>)"
            ok=0
        fi
        all_out+="$out"$'\n'
    done

    local nested edge_rendered
    if nested=$(render_app_template_crs "$all_out"); then
        all_out+="$nested"$'\n'
    else
        _err "ERROR: rendering app-template HelmChart CRs failed"
        ok=0
    fi
    if edge_rendered=$(render_edge_helmcharts "$all_out"); then
        all_out+="$edge_rendered"$'\n'
    else
        _err "ERROR: rendering self-managed Traefik HelmChart CRs failed"
        ok=0
    fi

    check_rendered_paths "$all_out" "$config_file" || ok=0
    check_san_routes "$all_out" "$config_file" || ok=0
    check_edge_rbac "$all_out" || ok=0
    check_psa_namespaces "$all_out" || ok=0
    check_pod_security "$all_out" || ok=0
    [ "$ok" = 1 ]
}

# check_chart_repos <target_dir> — only approved Helm chart repos are allowed:
# official upstream project charts and maintained bjw-s app-template. Apps with
# version-sensitive charts pin image.repository/image.tag so Renovate tracks the
# app image.
check_chart_repos() {
    local target_dir="$1"
    local allowed=(
        "https://charts.authelia.com"
        "https://charts.jetstack.io"
        "https://crowdsecurity.github.io/helm-charts"
        "https://falcosecurity.github.io/charts"
        "https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts"
        "https://kubernetes-sigs.github.io/descheduler"
        "https://grafana.github.io/helm-charts"
        "https://grafana-community.github.io/helm-charts"
        "https://prometheus-community.github.io/helm-charts"
        "https://bjw-s-labs.github.io/helm-charts"
        "https://kubernetes-sigs.github.io/headlamp"
        "https://traefik.github.io/charts"
        "oci://ghcr.io/immich-app/immich-charts/immich"
        "oci://ghcr.io/seerr-team/seerr/seerr-chart"
        "https://helm.openwebui.com"
        "https://blog.pavelsklenar.com/home-assistant-helm-chart"
        "oci://ghcr.io/imranr98/charts"
        "oci://ghcr.io/rancher/local-path-provisioner/charts/local-path-provisioner"
    )
    local ok=1 f repo chart
    _allowed() {
        local ref="$1" candidate
        for candidate in "${allowed[@]}"; do
            [ "$ref" = "$candidate" ] && return 0
        done
        return 1
    }
    for f in "$target_dir"/k3s-base/templates/*.yaml "$target_dir"/k3s-apps/templates/*.yaml "$target_dir"/k3s-edge/templates/*.yaml; do
        [ -f "$f" ] || continue
        while IFS= read -r repo; do
            repo="${repo#"${repo%%[![:space:]]*}"}"
            repo="${repo#repo: }"
            repo="${repo%/}"
            if ! _allowed "$repo"; then
                _err "ERROR: unapproved Helm chart repo in ${f#"$INFRA_ROOT"/}: $repo"
                ok=0
            fi
        done < <(grep -hE '^  repo: ' "$f" || true)
        while IFS= read -r chart; do
            chart="${chart#"${chart%%[![:space:]]*}"}"
            chart="${chart#chart: }"
            case "$chart" in
                oci://*) ;;
                *) continue ;;
            esac
            if ! _allowed "$chart"; then
                _err "ERROR: unapproved Helm OCI chart in ${f#"$INFRA_ROOT"/}: $chart"
                ok=0
            fi
        done < <(grep -hE '^  chart: oci://' "$f" || true)
    done

    # Chart.yaml dependencies are not template files; check their repositories
    # against the same approved chart allowlist.
    local chart_file chart_repo
    for chart_file in "$target_dir"/k3s-*/Chart.yaml; do
        [ -f "$chart_file" ] || continue
        while IFS= read -r chart_repo; do
            chart_repo="${chart_repo#"${chart_repo%%[![:space:]]*}"}"
            chart_repo="${chart_repo#repository: }"
            chart_repo="${chart_repo%/}"
            case "$chart_repo" in
                file://*) continue ;; # local library chart dependency
            esac
            if ! _allowed "$chart_repo"; then
                _err "ERROR: unapproved Helm chart dependency in ${chart_file#"$INFRA_ROOT"/}: $chart_repo"
                ok=0
            fi
        done < <(grep -hE '^[[:space:]]+repository: ' "$chart_file" | grep -v '^[[:space:]]*#' || true)
    done
    [ "$ok" = 1 ]
}

# check_d4ta_images — the D4TA chart's image refs are split across
# repository/tag/digest in the committed values file, so check them here rather
# than relying on the raw image: ref scan.
check_d4ta_images() {
    local values="$INFRA_ROOT/targets/srv0/k3s-apps/values.yaml"
    [ -f "$values" ] || return 0
    local ok=1 module repo tag digest modules
    modules=$(yq -r '.d4ta.images | keys[]' "$values" 2>/dev/null || true)
    [ -n "$modules" ] || { _err "ERROR: d4ta.images is missing"; return 1; }
    while IFS= read -r module; do
        repo=$(yq -r ".d4ta.images.$module.repository // \"\"" "$values" 2>/dev/null || true)
        [ -n "$repo" ] && [ "$repo" != "null" ] || continue
        tag=$(yq -r ".d4ta.images.$module.tag // \"\"" "$values" 2>/dev/null || true)
        digest=$(yq -r ".d4ta.images.$module.digest // \"\"" "$values" 2>/dev/null || true)
        [ "$tag" = "latest" ] || { _err "ERROR: d4ta $module image tag must be latest"; ok=0; }
        if ! [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]]; then
            _err "ERROR: d4ta $module image digest is missing or invalid"
            ok=0
        fi
    done <<< "$modules"
    [ "$ok" = 1 ]
}

# check_compose_machine_env <target> — the generated Compose machine-fact .env
# (targets/<t>/compose/.env, written by prereqs.sh) supplies MY_UID,
# DOCKER_GID, MY_USERNAME, and the state paths to `docker compose`. A missing
# or stale file makes containers run as root and leaves bind mounts root-owned,
# so it is a deploy precondition. Host-local: only the target machine has it.
check_compose_machine_env() {
    local tgt="$1"
    local env_file="$INFRA_ROOT/targets/$tgt/compose/.env"
    local ok=1 got want

    if [ ! -f "$env_file" ]; then
        _err "ERROR: $env_file is missing — run scripts/prereqs.sh on $tgt"
        return 1
    fi
    if [ "$(stat -c '%a' "$env_file" 2>/dev/null || true)" != "600" ]; then
        _err "ERROR: $env_file is not mode 0600 (it carries host facts)"
        ok=0
    fi

    want="${MY_UID:-$(id -u)}"
    got="$(sed -n 's/^MY_UID=//p' "$env_file")"
    if [ "$got" != "$want" ]; then
        _err "ERROR: $env_file has MY_UID='$got' but this user is $want — re-run scripts/prereqs.sh"
        ok=0
    fi

    want="$(getent group docker | cut -d: -f3 || true)"
    got="$(sed -n 's/^DOCKER_GID=//p' "$env_file")"
    if [ -n "$want" ] && [ "$got" != "$want" ]; then
        _err "ERROR: $env_file has DOCKER_GID='$got' but the docker group is $want — re-run scripts/prereqs.sh"
        ok=0
    fi

    got="$(sed -n 's/^MY_USERNAME=//p' "$env_file")"
    [ -n "$got" ] || { _err "ERROR: $env_file has an empty MY_USERNAME — re-run scripts/prereqs.sh"; ok=0; }

    got="$(sed -n 's/^COMPOSE_STATE_DIR=//p' "$env_file")"
    [ -n "$got" ] || { _err "ERROR: $env_file has an empty COMPOSE_STATE_DIR — re-run scripts/prereqs.sh"; ok=0; }

    [ "$ok" = 1 ]
}

# check_runtime_state — srv0's PVCs bind to the live state tree under
# ~/infra_state. Deploying without it leaves claims unbound, so fail early.
check_runtime_state() {
    local state_dir="$INFRA_STATE_DIR"
    if [ ! -d "$state_dir/k3s_live_state/app-data" ]; then
        _err "ERROR: runtime state tree not found at $state_dir/k3s_live_state/app-data"
        _err "  create it (scripts/prereqs.sh initialises the state tree) before deploying"
        return 1
    fi
    return 0
}

# check_cluster_access — srv0 deploys run as the dev user against a root-only
# kubeconfig; without an unlock session helm/kubectl fail with a bare
# permission error. Warn here so the cause is obvious.
check_cluster_access() {
    command -v kubectl >/dev/null 2>&1 || return 0
    kubectl get nodes >/dev/null 2>&1 && return 0
    _err "WARNING: cannot reach the cluster — run scripts/kubeconfig-unlock.sh in another terminal before helm/kubectl deploy steps"
    return 0
}

# check_cluster_rbac — catch the two high-value RBAC regressions that the
# rendered-chart checks cannot see: Alloy must not regain cluster-wide Secret
# access, and no external IdP group may be bound to cluster-admin.
check_cluster_rbac() {
    command -v kubectl >/dev/null 2>&1 || return 0
    kubectl get nodes >/dev/null 2>&1 || return 0

    local ok=1 sa bad
    # AR-7: the upstream k8s-monitoring/Alloy chart re-adds secrets and RBAC
    # reach on every release. Keep this visible without making every deploy fail
    # until the chart can be replaced with a static Alloy deployment.
    if kubectl auth can-i get secrets -A --as=system:serviceaccount:platform:srv0-alloy >/dev/null 2>&1; then
        _err "WARNING: platform:srv0-alloy can read Secrets cluster-wide (AR-7)"
    fi
    if kubectl auth can-i create clusterrolebindings --as=system:serviceaccount:platform:srv0-alloy >/dev/null 2>&1; then
        _err "WARNING: platform:srv0-alloy can create ClusterRoleBindings (AR-7)"
    fi

    bad=$(kubectl get clusterrolebindings -o json 2>/dev/null | jq -r '
        .items[] | select(.roleRef.name == "cluster-admin") |
        .subjects[]? | select(.kind == "Group" and (.name | startswith("system:") | not)) |
        .name' | sort -u)
    if [ -n "$bad" ]; then
        _err "ERROR: non-system group(s) bound to cluster-admin: $bad"
        ok=0
    fi
    [ "$ok" = 1 ]
}

[ $# -ge 1 ] || usage
require_target "$1"
target_dir="$INFRA_ROOT/targets/$TARGET"
template_dir="$target_dir/config_template"
ok=1

# Global image-reference policy (raw image:/FROM refs, not chart values).
bash "$INFRA_ROOT/scripts/check-images.sh" || ok=0

if [ -d "$template_dir" ]; then
    check_config_files "$template_dir" "$INFRA_ROOT/config/$TARGET" || ok=0
    if [ -f "$template_dir/values.yaml" ]; then
        check_template_values "$template_dir/values.yaml" "$target_dir" || ok=0
    fi
else
    echo "validate: target '$TARGET' has no config_template (no secret variables) — nothing to check"
fi

check_global_config || ok=0

config_values="$INFRA_ROOT/config/$TARGET/values.yaml"

[ -d "$target_dir/k3s-base" ] && {
    check_d4ta_images || ok=0
    check_helm "$target_dir" || ok=0
    check_chart_repos "$target_dir" || ok=0
    check_resource_tiers "$target_dir" || ok=0
}

[ -d "$target_dir/compose" ] && { check_compose_mounts "$target_dir" || ok=0; }

# Deploy preconditions that only exist on the target machine: the Compose
# machine-fact .env and, on srv0, the runtime state tree and cluster access.
if [ "$(hostname)" = "$TARGET" ]; then
    if [ -d "$target_dir/compose" ]; then
        check_compose_machine_env "$TARGET" || ok=0
    fi
    if [ "$TARGET" = srv0 ]; then
        check_runtime_state || ok=0
        check_cluster_access
        check_cluster_rbac || ok=0
    fi
fi

# vps0's Authelia config is rendered from the committed base + config rules.
# The generated file only exists on vps0, so check it there.
if [ "$TARGET" = vps0 ] && [ -d "$target_dir/compose" ] && [ "$(hostname)" = vps0 ]; then
    bash "$INFRA_ROOT/scripts/render-vps0-authelia.sh" --check || ok=0
fi

# First-boot safety: the remaining user-facing apps are LAN/VPN-only while this is on.
if [ -f "$config_values" ]; then
    bootstrap=$(yq '.BOOTSTRAP_PRIVATE_APPS // "false"' "$config_values" 2>/dev/null || echo "false")
    if [ "$bootstrap" = "true" ]; then
        echo "WARNING: BOOTSTRAP_PRIVATE_APPS=true — Immich/Jellyfin/Linkwarden/Navidrome/Opodsync are LAN/VPN-only; set it to false after Authelia is Ready." >&2
    fi
fi

# Warn if the target node is missing its static labels.
if command -v kubectl >/dev/null 2>&1 && kubectl get node "$TARGET" >/dev/null 2>&1; then
    for label in hostpath-main external-exposed; do
        value=$(kubectl get node "$TARGET" -o jsonpath="{.metadata.labels.infra\.local/$label}" 2>/dev/null || true)
        [ "$value" = "true" ] || echo "WARNING: node $TARGET is missing infra.local/$label=true" >&2
    done

    main_count=$(kubectl get nodes -l infra.local/hostpath-main=true --no-headers 2>/dev/null | wc -l)
    if [ "$main_count" -gt 1 ]; then
        echo "WARNING: $main_count nodes carry infra.local/hostpath-main=true; the static Main PVs and nfs-server expect exactly one data node." >&2
    fi

    check_released_pvs
    check_cluster_hardware
fi

if [ "$ok" = 1 ]; then
    echo "validate: OK ($TARGET)"
    exit 0
fi
exit 1
