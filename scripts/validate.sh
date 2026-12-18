#!/bin/bash
# DESC: Validate one target. Config templates must have a filled counterpart in
# config/<target>/ with no placeholders and complete keys; k3s charts are linted
# and rendered with the real values; app-template HelmChart CRs are rendered too;
# the rendered manifests get the PSA and app pod-security gates. Image refs,
# Helm chart repos, compose mounts and shell/YAML style are checked with the
# standard repo tools. Schema validation uses kubeconform when installed (CI);
# the host does not need it.
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/common.sh"

usage() {
    echo "Usage: $(basename "$0") <target>"
    echo
    echo "Checks:"
    echo "  - config/<target>/ mirrors config_template/ with no placeholders and complete keys"
    echo "  - compose config renders and config/ mounts exist"
    echo "  - helm lint + template for k3s-base/apps/edge, plus app-template CRs"
    echo "  - PSA labels, app pod security, resource tiers and Helm chart allowlist"
    echo "  - image policy, shellcheck and yamllint"
    echo "  - kubeconform schema validation when the binary is installed (CI)"
    exit "${1:-1}"
}

_err() { echo "validate: $*" >&2; }

# check_yaml_vars <template> <config> — VARS completeness + placeholders, key names only.
check_yaml_vars() {
    local template="$1" config_file="$2"
    local ok=1

    local missing
    missing=$(comm -23 \
        <(yq '. | keys | .[]' "$template" | sort) \
        <(yq '. | keys | .[]' "$config_file" | sort))
    if [ -n "$missing" ]; then
        _err "ERROR: $config_file is missing required variables:"
        awk '{print "  " $0}' <<<"$missing" >&2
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
    # credentials, ...): scan every string scalar under each key.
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

    local missing
    missing=$(comm -23 \
        <(grep -oE '^[A-Z_][A-Z_0-9]*=' "$template" | tr -d '=' | sort) \
        <(grep -oE '^[A-Z_][A-Z_0-9]*=' "$config_file" | tr -d '=' | sort))
    if [ -n "$missing" ]; then
        _err "ERROR: $config_file is missing required variables:"
        awk '{print "  " $0}' <<<"$missing" >&2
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
    local ok=1 f src
    # config/ is gitignored and only present on the target. Skip the mount
    # existence check elsewhere; the compose render below is skipped too.
    [ -d "$INFRA_ROOT/config/$TARGET" ] || return 0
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

# check_compose_config <target_dir> — render docker compose with the real env
# when this checkout has it. CI and non-target machines skip this step.
check_compose_config() {
    local target_dir="$1"
    local -a args=()
    local f
    command -v docker >/dev/null 2>&1 || return 0
    docker compose version >/dev/null 2>&1 || return 0
    # A target's real compose env only exists on that machine (config/ is
    # gitignored). Do not try to render with placeholders or missing vars.
    if [ -d "$target_dir/config_template" ] &&
        [ ! -f "$INFRA_ROOT/config/$TARGET/compose.env" ]; then
        return 0
    fi

    [ -f "$INFRA_ROOT/config/$TARGET/compose.env" ] &&
        args+=(--env-file "$INFRA_ROOT/config/$TARGET/compose.env")
    for f in "$target_dir"/compose/compose.yaml "$target_dir"/compose/compose.private.yaml; do
        [ -f "$f" ] && args+=(-f "$f")
    done
    # The machine-fact .env is generated on the target by Ansible.
    if [ ! -f "$target_dir/compose/.env" ]; then
        return 0
    fi
    args+=(--env-file "$target_dir/compose/.env")

    if ! docker compose "${args[@]}" config --quiet; then
        _err "ERROR: docker compose config failed for $TARGET"
        return 1
    fi
}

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

# check_d4ta_images — the D4TA chart's image refs are split across
# repository/tag/digest in the committed values file.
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

# check_resource_tiers <target_dir> — container resources come from the
# infra.resources ladder, never from raw keys.
check_resource_tiers() {
    local target_dir="$1"
    local hits files=()
    local f
    for f in "$target_dir"/k3s-base/templates/*.yaml \
        "$target_dir"/k3s-apps/templates/*.yaml \
        "$target_dir"/k3s-edge/templates/*.yaml; do
        [ -f "$f" ] || continue
        # RuntimeClass overhead.podFixed is not container resources.
        [ "$(basename "$f")" = "kata-runtime.yaml" ] && continue
        files+=("$f")
    done
    hits=$(grep -rnE '^[[:space:]]+(memory|cpu):[[:space:]]*[^[:space:]]' \
        "${files[@]}" 2>/dev/null || true)
    if [ -n "$hits" ]; then
        _err "ERROR: raw memory/cpu values in templates — use include \"infra.resources\""
        printf '%s\n' "$hits" >&2
        return 1
    fi
    return 0
}

check_psa_namespaces() {
    local rendered="$1" ok=1 name enforce warn audit
    while IFS=$'\t' read -r name enforce warn audit; do
        case "$name" in
            platform | apps-privileged | edge | system-upgrade | backup)
                if [ "$enforce" != "privileged" ]; then
                    _err "ERROR: $name PSA enforce is '$enforce' (expected privileged)"
                    ok=0
                fi
                ;;
            base | apps | kyverno)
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

# check_app_security <rendered> — the native app pods in `apps` keep the
# baseline: no token automount unless the pod uses the API, no privilege
# escalation, all capabilities dropped, RuntimeDefault seccomp.
check_app_security() {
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
            logtfy | d4ta-flow | headlamp) ;; # dedicated SA: pod logs / pods-exec / K8s API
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

    while IFS=$'\t' read -r name ckind cname ape drop sec; do
        [ -n "$name" ] || continue
        [ "$ape" = "true" ] || { _err "ERROR: $name $ckind $cname allows privilege escalation"; ok=0; }
        [ "$drop" = "true" ] || { _err "ERROR: $name $ckind $cname does not drop ALL capabilities"; ok=0; }
        [ "$sec" = "true" ] || { _err "ERROR: $name $ckind $cname has no RuntimeDefault seccomp profile"; ok=0; }
    done < <(yq -N -o=json '
        select((.kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet") and
               .metadata.namespace == "apps")' <<<"$rendered" 2>/dev/null |
        jq -r '.metadata.name as $n | .spec.template.spec as $p |
            ((($p.containers // []) | map(. + {_kind: "container"})) +
             (($p.initContainers // []) | map(. + {_kind: "init container"})))[] |
            [$n, ._kind, .name,
             (.securityContext.allowPrivilegeEscalation == false),
             ((.securityContext.capabilities.drop // []) | index("ALL") != null),
             ((.securityContext.seccompProfile.type // "") == "RuntimeDefault" or
              ($p.securityContext.seccompProfile.type // "") == "RuntimeDefault")] |
            map(tostring) | @tsv' 2>/dev/null || true)

    [ "$ok" = 1 ]
}

# check_kata_runtime <rendered> — the microVM RuntimeClass exists, and
# microVM pods stay user-space pods: no host namespaces, hostPorts, hostPath,
# privileged containers, host devices, or spc_t (which would move the VMM out
# of container_kvm_t).
check_kata_runtime() {
    local rendered="$1" ok=1 handler kind name ns rc hostnet hostpid hostpath privileged device hostport selinux
    handler=$(yq -N -r 'select(.kind == "RuntimeClass" and .metadata.name == "kata-qemu-runtime-rs") | .handler' \
        <<<"$rendered" 2>/dev/null | head -1)
    if [ "$handler" != "kata-qemu-runtime-rs" ]; then
        _err "ERROR: RuntimeClass kata-qemu-runtime-rs is missing or has an unexpected handler"
        ok=0
    fi

    local rows
    if ! rows=$(yq -N -o=json '
        select((.kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet") and
               (.spec.template.spec.runtimeClassName // "") != "") |
        {"kind": .kind, "name": .metadata.name, "ns": (.metadata.namespace // ""),
         "rc": .spec.template.spec.runtimeClassName, "pod": .spec.template.spec}' \
        <<<"$rendered" 2>/dev/null |
        jq -r 'select(.name != null) | . as $d | ($d.pod // {}) as $p |
            (($p.containers // []) + ($p.initContainers // [])) as $cs |
            [ $d.kind, $d.name, ($d.ns // ""), ($d.rc // ""),
              (($p.hostNetwork // false) | tostring),
              (($p.hostPID // false) | tostring),
              ((($p.volumes // []) | any(.hostPath != null)) | tostring),
              (($cs | any(.securityContext.privileged == true)) | tostring),
              (($cs | any((((.resources.requests // {}) + (.resources.limits // {})) |
                      keys | any(startswith("infra.local/"))))) | tostring),
              (($cs | any((.ports // []) | any(.hostPort != null))) | tostring),
              (((($p.securityContext.seLinuxOptions.type // "") == "spc_t") or
                ($cs | any(((.securityContext.seLinuxOptions.type // "") == "spc_t")))) | tostring)
            ] | @tsv'); then
        _err "ERROR: failed to evaluate microVM workload security fields"
        return 1
    fi

    while IFS=$'\t' read -r kind name ns rc hostnet hostpid hostpath privileged device hostport selinux; do
        [ -n "$name" ] || continue
        if [ "$rc" != "kata-qemu-runtime-rs" ]; then
            _err "ERROR: $kind $name uses disallowed RuntimeClass '$rc'"
            ok=0
        fi
        if [ "$hostnet" = "true" ] || [ "$hostpid" = "true" ] || [ "$privileged" = "true" ] ||
            [ "$device" = "true" ] || [ "$hostport" = "true" ] || [ "$selinux" = "true" ]; then
            _err "ERROR: microVM workload $kind $name uses host integration (hostNetwork=$hostnet hostPID=$hostpid privileged=$privileged device=$device hostPort=$hostport spc_t=$selinux)"
            ok=0
        fi
        if [ "$hostpath" = "true" ]; then
            _err "ERROR: microVM workload $kind $name uses hostPath"
            ok=0
        fi
    done <<<"$rows"

    [ "$ok" = 1 ]
}

# ensure_chart_deps <chart_dir> — build the gitignored dependencies on first
# run or after a chart bump.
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
        echo "validate: building Helm chart dependencies for $(basename "$chart_dir") (needs network)" >&2
        helm dependency build "$chart_dir" >/dev/null || {
            _err "ERROR: helm dependency build failed for $chart_dir"
            return 1
        }
    fi
}

# render_app_template_crs <rendered> — render the app-template HelmChart CRs
# so the security checks cover the charts K3s installs asynchronously.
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

# check_helm <target_dir> — lint and render each k3s chart with the real
# values, render app-template CRs, then run the rendered-manifest gates.
check_helm() {
    local target_dir="$1"
    local config_file="$INFRA_ROOT/config/$TARGET/values.yaml"
    [ -f "$config_file" ] || config_file="$target_dir/config_template/values.yaml"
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

    local nested
    if nested=$(render_app_template_crs "$all_out"); then
        all_out+="$nested"$'\n'
    else
        _err "ERROR: rendering app-template HelmChart CRs failed"
        ok=0
    fi

    check_psa_namespaces "$all_out" || ok=0
    check_app_security "$all_out" || ok=0
    check_kata_runtime "$all_out" || ok=0

    if command -v kubeconform >/dev/null 2>&1; then
        if ! kubeconform -strict -ignore-missing-schemas -summary - <<<"$all_out"; then
            _err "ERROR: kubeconform rejected rendered manifests"
            ok=0
        fi
    fi

    if command -v kyverno >/dev/null 2>&1 && [ -f "$target_dir/k3s-kyverno/templates/policies.yaml" ]; then
        local policy_file policy_out resources_file
        policy_file="$(umask 077; mktemp)"
        resources_file="$(umask 077; mktemp)"
        printf '%s\n' "$all_out" >"$resources_file"
        if ! policy_out=$(helm template srv0-kyverno "$target_dir/k3s-kyverno" -n kyverno \
            -f "$target_dir/k3s-kyverno/values.yaml" --show-only templates/policies.yaml 2>&1) ||
            ! printf '%s\n' "$policy_out" >"$policy_file"; then
            _err "ERROR: rendering Kyverno policies failed:"
            printf '%s\n' "$policy_out" >&2
            ok=0
        elif ! kyverno apply "$policy_file" --resource "$resources_file" >/dev/null 2>&1; then
            _err "ERROR: rendered manifests failed Kyverno policy checks"
            kyverno apply "$policy_file" --resource "$resources_file" >&2 || true
            ok=0
        fi
        rm -f "$policy_file" "$resources_file"
    fi

    if command -v helm >/dev/null 2>&1 && helm plugin list 2>/dev/null | grep -q '^unittest[[:space:]]'; then
        local test_chart
        for test_chart in k3s-base k3s-apps k3s-edge; do
            if ! helm unittest "$target_dir/$test_chart" >/dev/null 2>&1; then
                _err "ERROR: helm unittest failed ($test_chart)"
                helm unittest "$target_dir/$test_chart" >&2 || true
                ok=0
            fi
        done
    fi

    local extra_chart extra_ns
    for extra_chart in k3s-kyverno k3s-backup; do
        [ -d "$target_dir/$extra_chart" ] || continue
        extra_ns="${extra_chart#k3s-}"
        ensure_chart_deps "$target_dir/$extra_chart" || { ok=0; continue; }
        if ! helm lint "$target_dir/$extra_chart" -f "$target_dir/$extra_chart/values.yaml" >/dev/null 2>&1; then
            _err "ERROR: helm lint failed ($extra_chart)"
            ok=0
        fi
        if ! helm template "$TARGET-$extra_ns" "$target_dir/$extra_chart" \
            -n "$extra_ns" -f "$target_dir/$extra_chart/values.yaml" >/dev/null 2>&1; then
            _err "ERROR: helm template failed ($extra_chart)"
            ok=0
        fi
    done

    [ "$ok" = 1 ]
}

# check_chart_repos <target_dir> — only approved Helm chart repos are allowed.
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
        "https://traefik.github.io/charts"
        "oci://ghcr.io/immich-app/immich-charts/immich"
        "https://blog.pavelsklenar.com/home-assistant-helm-chart"
        "oci://ghcr.io/imranr98/charts"
        "oci://ghcr.io/rancher/local-path-provisioner/charts/local-path-provisioner"
        "https://charts.rustfs.com"
        "https://velero-io.github.io/helm-chart"
        "https://kyverno.github.io/kyverno"
    )
    local ok=1 f repo chart chart_file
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

    for chart_file in "$target_dir"/k3s-*/Chart.yaml; do
        [ -f "$chart_file" ] || continue
        while IFS= read -r repo; do
            repo="${repo#"${repo%%[![:space:]]*}"}"
            repo="${repo#repository: }"
            repo="${repo%/}"
            case "$repo" in
                file://*) continue ;;
            esac
            if ! _allowed "$repo"; then
                _err "ERROR: unapproved Helm chart dependency in ${chart_file#"$INFRA_ROOT"/}: $repo"
                ok=0
            fi
        done < <(grep -hE '^[[:space:]]+repository: ' "$chart_file" | grep -v '^[[:space:]]*#' || true)
    done
    [ "$ok" = 1 ]
}

check_shell_yaml() {
    local ok=1
    if command -v shellcheck >/dev/null 2>&1; then
        if ! find "$INFRA_ROOT/scripts" "$INFRA_ROOT/targets" -name '*.sh' -print0 |
            xargs -0 shellcheck; then
            _err "ERROR: shellcheck failed"
            ok=0
        fi
    fi
    if command -v ansible-lint >/dev/null 2>&1; then
        if ! (cd "$INFRA_ROOT/ansible" && ansible-lint . >/dev/null 2>&1); then
            _err "ERROR: ansible-lint failed"
            (cd "$INFRA_ROOT/ansible" && ansible-lint . >&2) || true
            ok=0
        fi
    fi
    if command -v yamllint >/dev/null 2>&1; then
        local yaml_out
        if ! yaml_out=$(yamllint -c "$INFRA_ROOT/.yamllint" \
            "$INFRA_ROOT"/targets/*/config_template \
            "$INFRA_ROOT"/targets/srv0/k3s-base/values.yaml \
            "$INFRA_ROOT"/targets/srv0/k3s-base/Chart.yaml \
            "$INFRA_ROOT"/targets/srv0/k3s-base/files \
            "$INFRA_ROOT"/targets/srv0/k3s-edge/values.yaml \
            "$INFRA_ROOT"/targets/srv0/k3s-edge/Chart.yaml \
            "$INFRA_ROOT"/targets/srv0/k3s-apps/values.yaml \
            "$INFRA_ROOT"/targets/srv0/k3s-apps/Chart.yaml \
            "$INFRA_ROOT"/targets/srv0/k3s-common/Chart.yaml \
            "$INFRA_ROOT"/targets/srv0/k3s-kyverno/Chart.yaml \
            "$INFRA_ROOT"/targets/srv0/k3s-kyverno/values.yaml \
            "$INFRA_ROOT"/targets/srv0/k3s-backup/Chart.yaml \
            "$INFRA_ROOT"/targets/srv0/k3s-backup/values.yaml \
            "$INFRA_ROOT"/targets/srv0/k3s-deploy-meta/Chart.yaml \
            "$INFRA_ROOT"/targets/srv0/k3s-deploy-meta/values.yaml \
            "$INFRA_ROOT"/ansible 2>&1); then
            echo "$yaml_out" >&2
            _err "ERROR: yamllint failed"
            ok=0
        fi
    fi
    [ "$ok" = 1 ]
}

case "${1:-}" in
    -h | --help) usage 0 ;;
esac
[ $# -ge 1 ] || usage
require_target "$1"
target_dir="$INFRA_ROOT/targets/$TARGET"
template_dir="$target_dir/config_template"
config_dir="$INFRA_ROOT/config/$TARGET"
ok=1

# Image policy is repo-wide, not target-specific.
bash "$INFRA_ROOT/scripts/check-images.sh" || ok=0

if [ -d "$template_dir" ] && [ -d "$config_dir" ]; then
    check_config_files "$template_dir" "$config_dir" || ok=0
elif [ -d "$template_dir" ]; then
    echo "validate: config/$TARGET not present — skipping secret config checks (template only)" >&2
fi

check_global_config || ok=0

if [ -d "$target_dir/k3s-base" ]; then
    check_d4ta_images || ok=0
    check_helm "$target_dir" || ok=0
    check_chart_repos "$target_dir" || ok=0
    check_resource_tiers "$target_dir" || ok=0
fi

if [ -d "$target_dir/compose" ]; then
    check_compose_mounts "$target_dir" || ok=0
    check_compose_config "$target_dir" || ok=0
fi

check_shell_yaml || ok=0

if [ "$ok" = 1 ]; then
    echo "validate: OK ($TARGET)"
    exit 0
fi
exit 1
