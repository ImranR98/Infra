#!/bin/bash
# Validation module: config mirror/placeholder checks, cross-target config
# checks, and D4TA/chart-values contract checks.


# check_yaml_vars <template> <config> — leaf completeness, placeholders, and no
# legacy flat UPPER_SNAKE sections.
check_yaml_vars() {
    local template="$1" config_file="$2"
    local ok=1

    local missing
    missing=$(comm -23 \
        <(yq -r '.. | path | select(length > 0) | map(tostring) | join(".")' "$template" | sort -u) \
        <(yq -r '.. | path | select(length > 0) | map(tostring) | join(".")' "$config_file" | sort -u))
    if [ -n "$missing" ]; then
        _err "ERROR: $config_file is missing required config paths:"
        awk '{print "  " $0}' <<<"$missing" >&2
        ok=0
    fi

    local flat
    flat=$(yq -r '. | keys | .[] | select(test("^[A-Z][A-Z0-9_]*$"))' "$config_file")
    if [ -n "$flat" ]; then
        _err "ERROR: $config_file uses legacy flat UPPER_SNAKE keys (use nested lowerCamelCase sections):"
        awk '{print "  " $0}' <<<"$flat" >&2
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

    # Scan every string scalar recursively (block scalars, JWKS PEM, users DB,
    # mosquitto credentials, ...).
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

check_global_config() {
    local ok=1
    local srv_domain srv_email vps_base vps_cloud vps_email profiles
    srv_domain="$(config_yaml srv0 .platform.domain || true)"
    srv_email="$(config_yaml srv0 .platform.ownerEmail || true)"
    vps_base="$(config_env vps0 BASE_SERVICES_DOMAIN || true)"
    vps_cloud="$(config_env vps0 CLOUD_SERVICES_DOMAIN || true)"
    vps_email="$(config_env vps0 DOMAIN_OWNER_EMAIL || true)"

    if [ -n "$srv_email" ] && [ -n "$vps_email" ] && [ "$srv_email" != "$vps_email" ]; then
        _err "ERROR: platform.ownerEmail differs between config/srv0/values.yaml and config/vps0/compose.env"
        ok=0
    fi
    if [ -n "$srv_domain" ] && [ -n "$vps_base" ] && [[ "$srv_domain" != *".$vps_base" ]]; then
        _err "WARNING: platform.domain '$srv_domain' does not end in BASE_SERVICES_DOMAIN '$vps_base'"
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

check_d4ta_images() {
    local values="$INFRA_ROOT/targets/srv0/chart/values.yaml"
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


# check_values_ownership <target_dir> — config_template/values.yaml and chart
# values.yaml files must own disjoint leaf keys (d4ta stays a merged map, but
# each leaf belongs to exactly one file).
check_values_ownership() {
    local target_dir="$1" ok=1
    local tpl="$target_dir/config_template/values.yaml"
    local cf="$target_dir/chart/values.yaml"
    [ -f "$tpl" ] && [ -f "$cf" ] || return 0
    local tpl_paths shared
    tpl_paths=$(yq -r '.. | select(tag != "!!map" and tag != "!!seq") | path | map(tostring) | join(".")' "$tpl" 2>/dev/null | sort)
    shared=$(comm -12 <(printf '%s\n' "$tpl_paths") <(yq -r '.. | select(tag != "!!map" and tag != "!!seq") | path | map(tostring) | join(".")' "$cf" 2>/dev/null | sort))
    if [ -n "$shared" ]; then
        _err "ERROR: duplicate values keys between config_template/values.yaml and ${cf#"$INFRA_ROOT"/}:"
        awk '{print "  " $0}' <<<"$shared" >&2
        ok=0
    fi
    [ "$ok" = 1 ]
}

# check_d4ta_contract <target_dir> <config_file> — keep the D4TA ingress host
# pinned to the suite's edge hostname and the chart ingress disabled.
check_d4ta_contract() {
    local target_dir="$1" config_file="$2" ok=1
    [ -f "$target_dir/chart/values.yaml" ] || return 0
    local domain host enabled chart_enabled
    domain=$(yq -r '.platform.domain // ""' "$config_file" 2>/dev/null || true)
    host=$(yq -r '.d4ta.ingress.host // ""' "$config_file" 2>/dev/null || true)
    enabled=$(yq -r '.d4ta.ingress.enabled // ""' "$config_file" 2>/dev/null || true)
    chart_enabled=$(yq -r '.d4ta.ingress.enabled // false' "$target_dir/chart/values.yaml" 2>/dev/null || true)
    [ -n "$enabled" ] || enabled="$chart_enabled"
    if [ -z "$host" ]; then
        _err "ERROR: d4ta.ingress.host is missing from $config_file"
        ok=0
    elif [ -n "$domain" ] && [ "$host" != "data.$domain" ] && [ "$host" != "data.<SERVICES_DOMAIN>" ]; then
        _err "ERROR: d4ta.ingress.host ('$host') must equal data.<platform.domain>"
        ok=0
    fi
    if [ "$enabled" != "false" ]; then
        _err "ERROR: d4ta.ingress.enabled must stay false in chart/values.yaml"
        ok=0
    fi
    [ "$ok" = 1 ]
}
