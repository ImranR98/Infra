#!/bin/bash
# Validation module: Helm chart lint/render, rendered-manifest security gates,
# resource-tier enforcement, chart repo allowlist, and proxy NO_PROXY coverage.


# check_resource_tiers <target_dir> — container resources come from the
# infra.resources ladder, never from raw keys. Templates and chart values are
# scanned; the two upstream Alloy subchart blocks in chart/values.yaml are
# the only allowed raw exception (upstream values cannot call the helper).
check_resource_tiers() {
    local target_dir="$1"
    local hits templates=() f vf="$target_dir/chart/values.yaml" vhits
    while IFS= read -r f; do
        # RuntimeClass overhead.podFixed is not container resources.
        [ "$(basename "$f")" = "kata-runtime.yaml" ] && continue
        templates+=("$f")
    done < <(find "$target_dir"/chart/templates -type f -name '*.yaml' 2>/dev/null | sort)
    if [ ${#templates[@]} -gt 0 ]; then
        hits=$(grep -rnE '^[[:space:]]+(memory|cpu):[[:space:]]*[^[:space:]]' \
            "${templates[@]}" 2>/dev/null || true)
        if [ -n "$hits" ]; then
            _err "ERROR: raw memory/cpu values in templates — use include \"infra.resources\""
            printf '%s\n' "$hits" >&2
            return 1
        fi
    fi
    if [ -f "$vf" ]; then
        vhits=$(yq 'del(.alloy-metrics, .alloy-logs)
            | .. | select(tag == "!!map" and has("resources")) | .resources
            | select(tag == "!!map" and (has("requests") or has("limits")))
            | select((((.requests // {}) | keys) + ((.limits // {}) | keys))
                | any_c(. == "cpu" or . == "memory"))' "$vf" 2>/dev/null || true)
        if [ -n "$vhits" ] && [ "$vhits" != "null" ]; then
            _err "ERROR: raw memory/cpu resources in ${vf#"$INFRA_ROOT"/} — use an infra.resources tier (Alloy subchart blocks are the only exception)"
            return 1
        fi
    fi
    return 0
}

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

# check_no_proxy <rendered> — every Service in the app namespaces must be listed
# in the shared NO_PROXY value (chart/templates/_proxy.tpl).
check_no_proxy() {
    local rendered="$1" ok=1 no_proxy entries svc
    no_proxy=$(yq -N -r 'select(.kind == "ConfigMap" and .metadata.name == "egress-proxy-env" and .metadata.namespace == "apps") | .data.NO_PROXY' <<<"$rendered" 2>/dev/null | head -1)
    if [ -z "$no_proxy" ]; then
        _err "ERROR: rendered egress-proxy-env ConfigMap has no NO_PROXY value"
        return 1
    fi
    entries=",$no_proxy,"
    while IFS= read -r svc; do
        [ -n "$svc" ] || continue
        case "$entries" in
            *",$svc,"*) ;;
            *)
                _err "ERROR: NO_PROXY is missing app Service '$svc' (targets/srv0/chart/templates/_proxy.tpl)"
                ok=0
                ;;
        esac
    done < <(yq -N -r 'select(.kind == "Service" and (.metadata.namespace == "apps" or .metadata.namespace == "apps-privileged")) | .metadata.name' <<<"$rendered" 2>/dev/null | sort -u)
    [ "$ok" = 1 ]
}

check_helm() {
    local target_dir="$1"
    local config_file="$INFRA_ROOT/config/$TARGET/values.yaml"
    [ -f "$config_file" ] || config_file="$target_dir/config_template/values.yaml"
    local ok=1

    local chart_dir="$target_dir/chart" ns=base release="$TARGET" vars_args out all_out=""
    if [ -d "$chart_dir" ]; then
        vars_args=(-f "$chart_dir/values.yaml")
        [ -f "$config_file" ] && vars_args+=(-f "$config_file")

        ensure_chart_deps "$chart_dir" || { ok=0; }

        if [ "$ok" = 1 ] && ! helm lint "$chart_dir" "${vars_args[@]}" >/dev/null 2>&1; then
            _err "ERROR: helm lint failed (srv0 chart)"
            ok=0
        fi

        if [ "$ok" = 1 ]; then
            out=$(helm template "$release" "$chart_dir" -n "$ns" \
                "${vars_args[@]}" 2>&1) || {
                _err "ERROR: helm template (srv0 chart) failed:"
                echo "$out" >&2
                ok=0
                out=""
            }
            if grep -q '<no value>' <<<"$out"; then
                _err "ERROR: helm template (srv0 chart) rendered missing values (<no value>)"
                ok=0
            fi
            all_out+="$out"$'\n'
        fi
    fi

    check_d4ta_contract "$target_dir" "$config_file" || ok=0
    check_no_proxy "$all_out" || ok=0
    check_psa_namespaces "$all_out" || ok=0
    check_app_security "$all_out" || ok=0
    check_kata_runtime "$all_out" || ok=0

    if command -v kubeconform >/dev/null 2>&1; then
        if ! kubeconform -strict -ignore-missing-schemas -summary - <<<"$all_out"; then
            _err "ERROR: kubeconform rejected rendered manifests"
            ok=0
        fi
    fi

    [ "$ok" = 1 ]
}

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
        "https://traefik.github.io/charts"
        "oci://ghcr.io/immich-app/immich-charts/immich"
        "https://blog.pavelsklenar.com/home-assistant-helm-chart"
        "oci://ghcr.io/imranr98/charts"
        "oci://ghcr.io/rancher/local-path-provisioner/charts/local-path-provisioner"
    )
    local ok=1 f repo chart chart_file
    _allowed() {
        local ref="$1" candidate
        for candidate in "${allowed[@]}"; do
            [ "$ref" = "$candidate" ] && return 0
        done
        return 1
    }
    local -a tpl_files=()
    while IFS= read -r f; do tpl_files+=("$f"); done < <(find "$target_dir"/chart/templates -type f -name '*.yaml' 2>/dev/null | sort)
    for f in "${tpl_files[@]}"; do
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

    chart_file="$target_dir/chart/Chart.yaml"
    if [ -f "$chart_file" ]; then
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
    fi
    [ "$ok" = 1 ]
}
