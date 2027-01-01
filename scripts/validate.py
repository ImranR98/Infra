#!/usr/bin/env python3
"""Validate one Infra target.

Checks config mirroring/placeholders, chart values ownership and D4TA
contracts, Helm render/security gates, Compose renders/mounts, resource
tiers, image/chart policy, shell/YAML/doc linting, and optional kubeconform
schema validation. Validation never prints secret values.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
ALLOWED_CHART_REPOS = {
    "https://charts.authelia.com",
    "https://charts.jetstack.io",
    "https://crowdsecurity.github.io/helm-charts",
    "https://falcosecurity.github.io/charts",
    "https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts",
    "https://kubernetes-sigs.github.io/descheduler",
    "https://grafana.github.io/helm-charts",
    "https://grafana-community.github.io/helm-charts",
    "https://fluent.github.io/helm-charts",
    "https://prometheus-community.github.io/helm-charts",
    "https://traefik.github.io/charts",
    "oci://ghcr.io/immich-app/immich-charts/immich",
    "https://blog.pavelsklenar.com/home-assistant-helm-chart",
    "oci://ghcr.io/imranr98/charts",
    "oci://ghcr.io/rancher/local-path-provisioner/charts/local-path-provisioner",
}

PLACEHOLDER_EXACT = {"change_me", "changeme", "abc", "REPLACE_ME"}
PLACEHOLDER_RE = re.compile(r"change_me|changeme|REPLACE_ME|<[A-Za-z0-9 _./-]+>|p=abc")


def host_timezone() -> str:
    if shutil.which("timedatectl"):
        result = subprocess.run(
            ["timedatectl", "show", "-p", "Timezone", "--value"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            check=False,
        )
        if result.returncode == 0 and result.stdout.strip():
            return result.stdout.strip()
    localtime = Path("/etc/localtime")
    if localtime.is_symlink():
        target = str(localtime.resolve())
        if "/zoneinfo/" in target:
            return target.split("/zoneinfo/", 1)[1].strip("/")
    timezone_file = Path("/etc/timezone")
    if timezone_file.is_file():
        value = timezone_file.read_text(encoding="utf-8").strip()
        if value:
            return value
    return "UTC"


class Validator:
    def __init__(self, target: str) -> None:
        self.target = target
        self.target_dir = ROOT / "targets" / target
        self.template_dir = self.target_dir / "config_template"
        self.config_dir = ROOT / "config" / target
        self.ok = True

    def error(self, message: str) -> None:
        print(f"validate: ERROR: {message}", file=sys.stderr)
        self.ok = False

    def warning(self, message: str) -> None:
        print(f"validate: WARNING: {message}", file=sys.stderr)

    # ---- helpers ---------------------------------------------------------

    def load_yaml(self, path: Path):
        try:
            with path.open(encoding="utf-8") as fh:
                return yaml.safe_load(fh)
        except (OSError, yaml.YAMLError) as exc:
            self.error(f"cannot parse {path}: {exc}")
            return None

    @staticmethod
    def flatten_paths(value, prefix=()):
        if prefix:
            yield ".".join(str(part) for part in prefix)
        if isinstance(value, dict):
            for key, child in value.items():
                yield from Validator.flatten_paths(child, prefix + (key,))
        elif isinstance(value, list):
            for index, child in enumerate(value):
                yield from Validator.flatten_paths(child, prefix + (index,))

    @staticmethod
    def leaf_paths(value, prefix=()):
        if isinstance(value, dict):
            for key, child in value.items():
                yield from Validator.leaf_paths(child, prefix + (key,))
        elif isinstance(value, list):
            for index, child in enumerate(value):
                yield from Validator.leaf_paths(child, prefix + (index,))
        elif prefix:
            yield ".".join(str(part) for part in prefix)

    def config_yaml(self, target: str, path: str):
        file = ROOT / "config" / target / "values.yaml"
        data = self.load_yaml(file) if file.exists() else {}
        value = data
        for part in path.strip(".").split("."):
            if not isinstance(value, dict) or part not in value:
                return ""
            value = value[part]
        if value is None:
            return ""
        if isinstance(value, bool):
            return "true" if value else "false"
        return str(value)

    @staticmethod
    def config_env(target: str, key: str) -> str:
        file = ROOT / "config" / target / "compose.env"
        if not file.exists():
            return ""
        result = subprocess.run(
            ["bash", "-c", 'set -a; . "$1" >/dev/null 2>&1; printf "%s" "${!2-}"', "_", str(file), key],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            check=False,
        )
        return result.stdout

    # ---- config mirroring ------------------------------------------------

    def check_yaml_vars(self, template: Path, config_file: Path) -> None:
        template_data = self.load_yaml(template)
        config_data = self.load_yaml(config_file)
        if template_data is None or config_data is None:
            return
        missing = sorted(set(self.flatten_paths(template_data)) - set(self.flatten_paths(config_data)))
        if missing:
            self.error(f"{config_file} is missing required config paths:")
            for item in missing:
                print(f"  {item}", file=sys.stderr)
        if isinstance(config_data, dict):
            flat = sorted(str(key) for key in config_data if re.fullmatch(r"[A-Z][A-Z0-9_]*", str(key)))
            if flat:
                self.error(f"{config_file} uses legacy flat UPPER_SNAKE keys (use nested lowerCamelCase sections):")
                for item in flat:
                    print(f"  {item}", file=sys.stderr)
        if isinstance(config_data, dict):
            placeholders = []
            for key, value in config_data.items():
                if isinstance(value, str):
                    trimmed = value.strip()
                    if trimmed in PLACEHOLDER_EXACT or re.fullmatch(r"<.*>", trimmed):
                        placeholders.append(str(key))
            if placeholders:
                self.error(f"{config_file}: these variables have placeholder values:")
                for item in sorted(placeholders):
                    print(f"  {item}", file=sys.stderr)
            nested = []
            for key, value in config_data.items():
                if self._has_placeholder(value):
                    nested.append(str(key))
            if nested:
                self.error(f"{config_file}: these variables have placeholder values:")
                for item in sorted(nested):
                    print(f"  {item}", file=sys.stderr)

    @staticmethod
    def _has_placeholder(value) -> bool:
        if isinstance(value, str):
            return re.search(PLACEHOLDER_RE, value) is not None
        if isinstance(value, dict):
            return any(Validator._has_placeholder(v) for v in value.values())
        if isinstance(value, list):
            return any(Validator._has_placeholder(v) for v in value)
        return False

    def check_env_vars(self, template: Path, config_file: Path) -> None:
        def keys(path: Path):
            found = set()
            for line in path.read_text(encoding="utf-8").splitlines():
                match = re.match(r"^([A-Z_][A-Z_0-9]*)=", line)
                if match:
                    found.add(match.group(1))
            return found

        missing = sorted(keys(template) - keys(config_file))
        if missing:
            self.error(f"{config_file} is missing required variables:")
            for item in missing:
                print(f"  {item}", file=sys.stderr)
        placeholders = []
        for line in config_file.read_text(encoding="utf-8").splitlines():
            if not re.match(r"^[A-Z_][A-Z_0-9]*=", line):
                continue
            key, value = line.split("=", 1)
            value = value.strip(" \t\"'")
            value = re.sub(r"[ \t]+#.*$", "", value)
            if value in PLACEHOLDER_EXACT or re.fullmatch(r"<.*>", value):
                placeholders.append(key)
        if placeholders:
            self.error(f"{config_file}: these variables have placeholder values:")
            for item in sorted(placeholders):
                print(f"  {item}", file=sys.stderr)

    def check_config_files(self) -> None:
        if not self.config_dir.exists():
            self.error(f"{self.config_dir} not found — create it from the template:")
            print(f"  cp -r {self.template_dir} {self.config_dir}   (then fill in the real values)", file=sys.stderr)
            return
        for template in sorted(p for p in self.template_dir.rglob("*") if p.is_file()):
            rel = template.relative_to(self.template_dir)
            config_file = self.config_dir / rel
            if not config_file.exists():
                self.error(f"missing config file: {config_file} (template: {template})")
                continue
            if rel.as_posix() == "values.yaml":
                self.check_yaml_vars(template, config_file)
            elif rel.as_posix() == "compose.env":
                self.check_env_vars(template, config_file)
            elif re.search(r"change_me|changeme|REPLACE_ME|<[A-Za-z0-9 _./-]+>", config_file.read_text(encoding="utf-8")):
                self.error(f"{config_file} still contains template placeholders")

    # ---- cross-target checks --------------------------------------------

    def check_global_config(self) -> None:
        srv_domain = self.config_yaml("srv0", ".platform.domain")
        srv_email = self.config_yaml("srv0", ".platform.ownerEmail")
        vps_base = self.config_env("vps0", "BASE_SERVICES_DOMAIN")
        vps_cloud = self.config_env("vps0", "CLOUD_SERVICES_DOMAIN")
        vps_email = self.config_env("vps0", "DOMAIN_OWNER_EMAIL")
        if srv_email and vps_email and srv_email != vps_email:
            self.error("platform.ownerEmail differs between config/srv0/values.yaml and config/vps0/compose.env")
        if srv_domain and vps_base and not srv_domain.endswith(f".{vps_base}"):
            self.warning(f"platform.domain '{srv_domain}' does not end in BASE_SERVICES_DOMAIN '{vps_base}'")
        if vps_cloud and vps_base and not vps_cloud.endswith(f".{vps_base}"):
            self.warning(f"CLOUD_SERVICES_DOMAIN '{vps_cloud}' does not end in BASE_SERVICES_DOMAIN '{vps_base}'")
        if self.target == "vps0":
            profiles = self.config_env("vps0", "COMPOSE_PROFILES").replace(" ", ",")
            if ",d4ta-agent," in f",{profiles},":
                agent_file = ROOT / "config" / "vps0" / "d4ta-agent" / "agent.json"
                if not agent_file.exists() or agent_file.stat().st_size == 0:
                    self.error("COMPOSE_PROFILES enables d4ta-agent but config/vps0/d4ta-agent/agent.json is missing")
                elif re.search(r"<[A-Za-z]", agent_file.read_text(encoding="utf-8")):
                    self.error("config/vps0/d4ta-agent/agent.json still contains template placeholders")

    def check_d4ta_images(self) -> None:
        values_file = ROOT / "targets" / "srv0" / "chart" / "values.yaml"
        if not values_file.exists():
            return
        data = self.load_yaml(values_file) or {}
        images = (data.get("d4ta") or {}).get("images")
        if not isinstance(images, dict) or not images:
            self.error("d4ta.images is missing")
            return
        for module, image in images.items():
            if not isinstance(image, dict):
                continue
            repo = image.get("repository") or ""
            if not repo:
                continue
            tag = image.get("tag") or ""
            digest = image.get("digest") or ""
            if tag != "latest":
                self.error(f"d4ta {module} image tag must be latest")
            if not re.fullmatch(r"sha256:[a-f0-9]{64}", str(digest)):
                self.error(f"d4ta {module} image digest is missing or invalid")

    def check_values_ownership(self) -> None:
        template = self.target_dir / "config_template" / "values.yaml"
        chart_values = self.target_dir / "chart" / "values.yaml"
        if not template.exists() or not chart_values.exists():
            return
        template_data = self.load_yaml(template)
        chart_data = self.load_yaml(chart_values)
        if template_data is None or chart_data is None:
            return
        shared = sorted(set(self.leaf_paths(template_data)) & set(self.leaf_paths(chart_data)))
        if shared:
            self.error(f"duplicate values keys between config_template/values.yaml and {chart_values.relative_to(ROOT)}:")
            for item in shared:
                print(f"  {item}", file=sys.stderr)

    def check_d4ta_contract(self, config_file: Path) -> None:
        if not (self.target_dir / "chart" / "values.yaml").exists():
            return
        config_data = self.load_yaml(config_file) or {}
        chart_data = self.load_yaml(self.target_dir / "chart" / "values.yaml") or {}

        def text(value):
            if isinstance(value, bool):
                return "true" if value else "false"
            if value is None:
                return ""
            return str(value)

        domain = text((config_data.get("platform") or {}).get("domain"))
        ingress = (config_data.get("d4ta") or {}).get("ingress") or {}
        host = text(ingress.get("host"))
        enabled = text(ingress.get("enabled")) or text((((chart_data.get("d4ta") or {}).get("ingress")) or {}).get("enabled", False))
        if not host:
            self.error(f"d4ta.ingress.host is missing from {config_file}")
        elif domain and host not in (f"data.{domain}", "data.<SERVICES_DOMAIN>"):
            self.error(f"d4ta.ingress.host ('{host}') must equal data.<platform.domain>")
        if enabled != "false":
            self.error("d4ta.ingress.enabled must stay false in chart/values.yaml")

    # ---- Helm / rendered manifests --------------------------------------

    def check_resource_tiers(self) -> None:
        chart = self.target_dir / "chart"
        templates = sorted(p for p in (chart / "templates").rglob("*.yaml")) if (chart / "templates").exists() else []
        hits = []
        for path in templates:
            if path.name == "kata-runtime.yaml":
                continue
            for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                if re.match(r"^[ \t]+(memory|cpu):[ \t]*\S", line):
                    hits.append(f"{path}:{lineno}:{line}")
        if hits:
            self.error('raw memory/cpu values in templates — use include "infra.resources"')
            for line in hits:
                print(line, file=sys.stderr)
        values_file = chart / "values.yaml"
        if values_file.exists():
            data = self.load_yaml(values_file)
            if isinstance(data, dict) and self._has_raw_resources(data):
                self.error(
                    f'raw memory/cpu resources in {values_file.relative_to(ROOT)} — use an infra.resources tier'
                )

    @staticmethod
    def _has_raw_resources(value) -> bool:
        if isinstance(value, dict):
            resources = value.get("resources")
            if isinstance(resources, dict):
                for section in ("requests", "limits"):
                    details = resources.get(section)
                    if isinstance(details, dict) and any(key in details for key in ("cpu", "memory")):
                        return True
            return any(Validator._has_raw_resources(child) for child in value.values())
        if isinstance(value, list):
            return any(Validator._has_raw_resources(child) for child in value)
        return False

    def ensure_chart_deps(self, chart_dir: Path) -> bool:
        chart_yaml = chart_dir / "Chart.yaml"
        if not chart_yaml.exists() or not re.search(r"^dependencies:", chart_yaml.read_text(encoding="utf-8"), re.M):
            return True
        charts = chart_dir / "charts"
        lock = chart_dir / "Chart.lock"
        tgz = sorted(charts.glob("*.tgz")) if charts.exists() else []
        need = not tgz
        if not need and lock.exists():
            lock_mtime = lock.stat().st_mtime
            need = not any(item.stat().st_mtime > lock_mtime for item in tgz)
        if need:
            print(f"validate: building Helm chart dependencies for {chart_dir.name} (needs network)", file=sys.stderr)
            result = subprocess.run(["helm", "dependency", "build", str(chart_dir)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if result.returncode != 0:
                self.error(f"helm dependency build failed for {chart_dir}")
                return False
        return True

    def workloads(self, rendered: list):
        for doc in rendered:
            if not isinstance(doc, dict):
                continue
            if doc.get("kind") in ("Deployment", "StatefulSet", "DaemonSet"):
                yield doc

    def check_psa_namespaces(self, rendered: list) -> None:
        for doc in rendered:
            if not isinstance(doc, dict) or doc.get("kind") != "Namespace":
                continue
            name = (doc.get("metadata") or {}).get("name", "")
            labels = (doc.get("metadata") or {}).get("labels") or {}
            enforce = labels.get("pod-security.kubernetes.io/enforce", "")
            warn = labels.get("pod-security.kubernetes.io/warn", "")
            audit = labels.get("pod-security.kubernetes.io/audit", "")
            if name in ("platform", "apps-privileged", "edge", "system-upgrade"):
                if enforce != "privileged":
                    self.error(f"{name} PSA enforce is '{enforce}' (expected privileged)")
            elif name in ("base", "apps"):
                if enforce != "baseline":
                    self.error(f"{name} PSA enforce is '{enforce}' (expected baseline)")
                if audit != "restricted" or warn != "restricted":
                    self.error(f"{name} PSA audit/warn must be restricted (got audit={audit} warn={warn})")

    def check_app_security(self, rendered: list) -> None:
        for doc in rendered:
            if isinstance(doc, dict) and doc.get("kind") == "Namespace" and (doc.get("metadata") or {}).get("name") == "apps":
                labels = (doc.get("metadata") or {}).get("labels") or {}
                warn = labels.get("pod-security.kubernetes.io/warn", "")
                if warn != "restricted":
                    self.error(f"apps namespace pod-security warn is '{warn}', expected restricted")
                break
        for doc in self.workloads(rendered):
            metadata = doc.get("metadata") or {}
            if metadata.get("namespace") != "apps":
                continue
            name = metadata.get("name", "")
            pod = ((doc.get("spec") or {}).get("template") or {}).get("spec") or {}
            if name not in ("d4ta-flow", "headlamp") and pod.get("automountServiceAccountToken") is not False:
                self.error(f"native app workload {name} does not disable service-account token automount")
            pod_sec = pod.get("securityContext") or {}
            pod_seccomp = (pod_sec.get("seccompProfile") or {}).get("type", "")
            for kind, field in (("container", "containers"), ("init container", "initContainers")):
                for container in pod.get(field) or []:
                    cname = container.get("name", "")
                    sec = container.get("securityContext") or {}
                    if sec.get("allowPrivilegeEscalation") is not False:
                        self.error(f"{name} {kind} {cname} allows privilege escalation")
                    drops = (sec.get("capabilities") or {}).get("drop") or []
                    if "ALL" not in drops:
                        self.error(f"{name} {kind} {cname} does not drop ALL capabilities")
                    container_seccomp = (sec.get("seccompProfile") or {}).get("type", "")
                    if container_seccomp != "RuntimeDefault" and pod_seccomp != "RuntimeDefault":
                        self.error(f"{name} {kind} {cname} has no RuntimeDefault seccomp profile")

    def check_kata_runtime(self, rendered: list) -> None:
        handler = None
        for doc in rendered:
            if isinstance(doc, dict) and doc.get("kind") == "RuntimeClass" and (doc.get("metadata") or {}).get("name") == "kata-qemu-runtime-rs":
                handler = doc.get("handler")
                break
        if handler != "kata-qemu-runtime-rs":
            self.error("RuntimeClass kata-qemu-runtime-rs is missing or has an unexpected handler")
        for doc in self.workloads(rendered):
            pod = ((doc.get("spec") or {}).get("template") or {}).get("spec") or {}
            rc = pod.get("runtimeClassName") or ""
            if not rc:
                continue
            name = (doc.get("metadata") or {}).get("name", "")
            kind = doc.get("kind", "")
            containers = (pod.get("containers") or []) + (pod.get("initContainers") or [])
            hostnet = bool(pod.get("hostNetwork", False))
            hostpid = bool(pod.get("hostPID", False))
            hostpath = any(isinstance(v, dict) and v.get("hostPath") is not None for v in (pod.get("volumes") or []))
            privileged = any((c.get("securityContext") or {}).get("privileged") is True for c in containers)
            device = any(
                any(str(key).startswith("infra.local/") for key in (((c.get("resources") or {}).get("requests") or {}) | ((c.get("resources") or {}).get("limits") or {})))
                for c in containers
            )
            hostport = any(
                any(isinstance(port, dict) and port.get("hostPort") is not None for port in (c.get("ports") or []))
                for c in containers
            )
            selinux = ((pod.get("securityContext") or {}).get("seLinuxOptions") or {}).get("type") == "spc_t" or any(
                ((c.get("securityContext") or {}).get("seLinuxOptions") or {}).get("type") == "spc_t" for c in containers
            )
            if rc != "kata-qemu-runtime-rs":
                self.error(f"{kind} {name} uses disallowed RuntimeClass '{rc}'")
            if hostnet or hostpid or privileged or device or hostport or selinux:
                self.error(
                    f"microVM workload {kind} {name} uses host integration "
                    f"(hostNetwork={str(hostnet).lower()} hostPID={str(hostpid).lower()} privileged={str(privileged).lower()} "
                    f"device={str(device).lower()} hostPort={str(hostport).lower()} spc_t={str(selinux).lower()})"
                )
            if hostpath:
                self.error(f"microVM workload {kind} {name} uses hostPath")

    def check_opencode(self, rendered: list) -> None:
        deployment = None
        service = None
        secret = None
        ingress = None
        for doc in rendered:
            if not isinstance(doc, dict):
                continue
            kind = doc.get("kind")
            meta = doc.get("metadata") or {}
            name = meta.get("name", "")
            namespace = meta.get("namespace", "")
            if kind == "Deployment" and name == "opencode" and namespace == "apps-privileged":
                deployment = doc
            elif kind == "Service" and name == "opencode" and namespace == "apps-privileged":
                service = doc
            elif kind == "Secret" and name == "opencode-secret" and namespace == "apps-privileged":
                secret = doc
            elif kind == "IngressRoute" and name == "oc-edge" and namespace == "edge":
                ingress = doc
        if deployment is None:
            self.error("opencode Deployment is missing from apps-privileged")
            return
        pod = ((deployment.get("spec") or {}).get("template") or {}).get("spec") or {}
        pod_sec = pod.get("securityContext") or {}
        containers = pod.get("containers") or []
        main = next((c for c in containers if c.get("name") == "opencode"), None)
        if main is None:
            self.error("opencode Deployment has no opencode container")
            return
        if pod.get("runtimeClassName") != "kata-qemu-runtime-rs":
            self.error("opencode Deployment must use runtimeClassName kata-qemu-runtime-rs")
        if pod_sec.get("runAsNonRoot") is not True:
            self.error("opencode Deployment must run as non-root")
        sec = main.get("securityContext") or {}
        if sec.get("allowPrivilegeEscalation") is not True:
            self.error("opencode container must allow privilege escalation for passwordless sudo")
        if "SETUID" not in (((sec.get("capabilities") or {}).get("add") or [])):
            self.error("opencode container must retain the capabilities needed for sudo")
        if service is None:
            self.error("opencode Service is missing from apps-privileged")
        if secret is None or not (secret.get("data") or {}).get("OPENCODE_PASSWORD"):
            self.error("opencode-secret is missing OPENCODE_PASSWORD")
        if ingress is None:
            self.error("edge IngressRoute oc-edge is missing")
        else:
            routes = ((ingress.get("spec") or {}).get("routes") or [])
            for route in routes:
                match = str(route.get("match") or "")
                mws = [m.get("name") for m in (route.get("middlewares") or []) if isinstance(m, dict)]
                if any(p in match for p in ("PathPrefix(`/api`)", "PathPrefix(`/auth`)", "PathPrefix(`/openapi.json`)")):
                    if "forwardauth-authelia" in mws:
                        self.error(f"opencode route {match} must not use Authelia forward-auth")
            root_routes = [
                route for route in routes
                if not any(p in str(route.get("match") or "") for p in ("PathPrefix(`/api`)", "PathPrefix(`/auth`)", "PathPrefix(`/openapi.json`)"))
            ]
            if not root_routes or not any(
                m.get("name") == "forwardauth-authelia"
                for route in root_routes
                for m in (route.get("middlewares") or [])
                if isinstance(m, dict)
            ):
                self.error("opencode web UI route must use Authelia forward-auth")
    def check_opencode_access(self, rendered: list) -> None:
        cluster_role = None
        kubeconfig = None
        emulator = None
        scaler_role = None
        device_plugin = None
        for doc in rendered:
            if not isinstance(doc, dict):
                continue
            kind = doc.get("kind")
            meta = doc.get("metadata") or {}
            name = meta.get("name", "")
            if kind == "ClusterRole" and name == "srv0-opencode-reader":
                cluster_role = doc
            elif kind == "ConfigMap" and name == "opencode-system-config" and meta.get("namespace") == "apps-privileged":
                kubeconfig = (doc.get("data") or {}).get("kubeconfig", "")
            elif kind == "Deployment" and name == "android-emulator" and meta.get("namespace") == "apps-privileged":
                emulator = doc
            elif kind == "Role" and name == "opencode-emulator-scaler":
                scaler_role = doc
            elif kind == "ConfigMap" and name == "generic-device-plugin":
                device_plugin = (doc.get("data") or {}).get("config.yaml", "")
        if cluster_role is None:
            self.error("ClusterRole srv0-opencode-reader is missing")
        else:
            for rule in cluster_role.get("rules") or []:
                resources = set(rule.get("resources") or [])
                verbs = set(rule.get("verbs") or [])
                if "secrets" in resources or "*" in resources:
                    self.error("opencode ClusterRole must not grant Secrets or wildcard resources")
                if resources & {"pods/exec", "pods/attach", "pods/portforward", "pods/proxy", "nodes/proxy", "serviceaccounts/token"}:
                    self.error("opencode ClusterRole grants forbidden pod/credential access")
                if verbs - {"get", "list", "watch"}:
                    self.error(f"opencode ClusterRole grants non-read verbs: {sorted(verbs)}")
        if not kubeconfig or "tokenFile:" not in kubeconfig or "token:" in kubeconfig:
            self.error("opencode kubeconfig must use a projected tokenFile and contain no static token")
        if emulator is None:
            self.error("android-emulator Deployment is missing from apps-privileged")
        else:
            if (emulator.get("spec") or {}).get("replicas") != 0:
                self.error("android-emulator Deployment must default to 0 replicas")
            pod = ((emulator.get("spec") or {}).get("template") or {}).get("spec") or {}
            containers = pod.get("containers") or []
            if not containers:
                self.error("android-emulator Deployment has no container")
            else:
                resources = (containers[0].get("resources") or {})
                for section in ("requests", "limits"):
                    if ((resources.get(section) or {}).get("infra.local/kvm")) != "1":
                        self.error("android-emulator must request infra.local/kvm=1 in requests and limits")
        if scaler_role is None:
            self.error("Role opencode-emulator-scaler is missing")
        else:
            for rule in scaler_role.get("rules") or []:
                if "deployments/scale" not in (rule.get("resources") or []):
                    continue
                if set(rule.get("resourceNames") or []) != {"android-emulator"}:
                    self.error("opencode emulator scaler Role must be limited to android-emulator")
                if set(rule.get("verbs") or []) - {"get", "patch", "update"}:
                    self.error("opencode emulator scaler Role has disallowed verbs")
        if not device_plugin or "name: kvm" not in device_plugin or "/dev/kvm" not in device_plugin:
            self.error("generic-device-plugin must expose infra.local/kvm via /dev/kvm")
        skill_path = ROOT / ".agents" / "skills" / "cluster-security-review" / "SKILL.md"
        if not skill_path.is_file():
            self.error("missing cluster-security-review skill at .agents/skills/cluster-security-review/SKILL.md")
        else:
            skill = skill_path.read_text(encoding="utf-8")
            if "name: cluster-security-review" not in skill or "since last review" not in skill:
                self.error("cluster-security-review skill is missing expected frontmatter or since-last behavior")

    def check_no_proxy(self, rendered: list) -> None:
        no_proxy = None
        for doc in rendered:
            if not isinstance(doc, dict):
                continue
            if (
                doc.get("kind") == "ConfigMap"
                and (doc.get("metadata") or {}).get("name") == "egress-proxy-env"
                and (doc.get("metadata") or {}).get("namespace") == "apps"
            ):
                no_proxy = (doc.get("data") or {}).get("NO_PROXY")
                break
        if not no_proxy:
            self.error("rendered egress-proxy-env ConfigMap has no NO_PROXY value")
            return
        entries = set(str(no_proxy).split(","))
        services = sorted(
            {
                (doc.get("metadata") or {}).get("name", "")
                for doc in rendered
                if isinstance(doc, dict)
                and doc.get("kind") == "Service"
                and (doc.get("metadata") or {}).get("namespace") in ("apps", "apps-privileged")
            }
        )
        for service in services:
            if service and service not in entries:
                self.error(
                    f"NO_PROXY is missing app Service '{service}' "
                    "(targets/srv0/chart/templates/base/network/egress-proxy-env.yaml)"
                )

    def check_helm(self) -> None:
        chart_dir = self.target_dir / "chart"
        config_file = ROOT / "config" / self.target / "values.yaml"
        if not config_file.exists():
            config_file = self.target_dir / "config_template" / "values.yaml"
        rendered_text = ""
        rendered = []
        if chart_dir.exists():
            args = ["-f", str(chart_dir / "values.yaml")]
            if config_file.exists():
                args += ["-f", str(config_file)]
            tz = host_timezone()
            args += [
                "--set-string",
                f"platform.timezone={tz}",
                "--set-string",
                f"d4ta.timezone={tz}",
            ]
            deps_ok = self.ensure_chart_deps(chart_dir)
            if deps_ok:
                lint = subprocess.run(["helm", "lint", str(chart_dir), *args], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                if lint.returncode != 0:
                    self.error("helm lint failed (srv0 chart)")
                else:
                    result = subprocess.run(
                        ["helm", "template", self.target, str(chart_dir), "-n", "base", *args],
                        stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT,
                        text=True,
                    )
                    if result.returncode != 0:
                        self.error("helm template (srv0 chart) failed:")
                        print(result.stdout, file=sys.stderr)
                    else:
                        rendered_text = result.stdout
                        if "<no value>" in rendered_text:
                            self.error("helm template (srv0 chart) rendered missing values (<no value>)")
                        try:
                            rendered = list(yaml.safe_load_all(rendered_text))
                        except yaml.YAMLError as exc:
                            self.error(f"failed to parse rendered manifests: {exc}")
        self.check_d4ta_contract(config_file)
        self.check_no_proxy(rendered)
        self.check_psa_namespaces(rendered)
        self.check_app_security(rendered)
        self.check_kata_runtime(rendered)
        self.check_opencode(rendered)
        self.check_opencode_access(rendered)
        if shutil.which("kubeconform"):
            result = subprocess.run(
                ["kubeconform", "-strict", "-ignore-missing-schemas", "-summary", "-"],
                input=rendered_text,
                text=True,
            )
            if result.returncode != 0:
                self.error("kubeconform rejected rendered manifests")

    def check_chart_repos(self) -> None:
        chart = self.target_dir / "chart"
        template_files = sorted(p for p in (chart / "templates").rglob("*.yaml")) if (chart / "templates").exists() else []
        for path in template_files:
            rel = path.relative_to(ROOT)
            for line in path.read_text(encoding="utf-8").splitlines():
                if re.match(r"^  repo: ", line):
                    repo = line.strip()[len("repo: ") :].rstrip("/")
                    if repo not in ALLOWED_CHART_REPOS:
                        self.error(f"unapproved Helm chart repo in {rel}: {repo}")
                elif re.match(r"^  chart: oci://", line):
                    chart_ref = line.strip()[len("chart: ") :]
                    if chart_ref not in ALLOWED_CHART_REPOS:
                        self.error(f"unapproved Helm OCI chart in {rel}: {chart_ref}")
        chart_file = chart / "Chart.yaml"
        if chart_file.exists():
            for line in chart_file.read_text(encoding="utf-8").splitlines():
                if re.match(r"^[ \t]+repository: ", line) and not re.match(r"^[ \t]*#", line):
                    repo = line.strip()[len("repository: ") :].rstrip("/")
                    if repo.startswith("file://"):
                        continue
                    if repo not in ALLOWED_CHART_REPOS:
                        self.error(f"unapproved Helm chart dependency in {chart_file.relative_to(ROOT)}: {repo}")

    # ---- Compose ---------------------------------------------------------

    def check_compose_mounts(self) -> None:
        if not self.config_dir.exists():
            return
        compose_dir = self.target_dir / "compose"
        for path in sorted(compose_dir.glob("compose*.yaml")):
            for line in path.read_text(encoding="utf-8").splitlines():
                match = re.match(r"^[ \t]*-[ \t]*(\.\./\.\./\.\./config/[A-Za-z0-9_./-]*)", line)
                if match and not (compose_dir / match.group(1)).is_file():
                    self.error(f"compose mount points at a missing file: {match.group(1)}")

    def check_compose_config(self) -> None:
        compose_dir = self.target_dir / "compose"
        if not compose_dir.is_dir() or not shutil.which("docker"):
            return
        if subprocess.run(["docker", "compose", "version"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode != 0:
            return
        args: list[str] = []
        config_env = ROOT / "config" / self.target / "compose.env"
        if not config_env.exists():
            config_env = self.target_dir / "config_template" / "compose.env"
        if config_env.exists():
            args += ["--env-file", str(config_env)]
        for name in ("compose.yaml", "compose.private.yaml"):
            path = compose_dir / name
            if path.exists():
                args += ["-f", str(path)]
        env_file = compose_dir / ".env"
        temp_env = None
        if not env_file.exists():
            fd, temp_name = tempfile.mkstemp(prefix="compose-validate-")
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(f"MY_UID={os.getuid()}\n")
                fh.write(f"HOST_TIMEZONE={host_timezone()}\n")
                docker_gid = ""
                try:
                    import grp  # local module

                    docker_gid = str(grp.getgrnam("docker").gr_gid)
                except (KeyError, ImportError):
                    docker_gid = "999"
                fh.write(f"DOCKER_GID={docker_gid}\nMY_USERNAME=compose-validate\n")
                fh.write("INFRA_STATE_DIR=/tmp/infra-compose-validate/state\n")
                fh.write("STATE_ROOT=/tmp/infra-compose-validate/state\n")
                fh.write("COMPOSE_STATE_DIR=/tmp/infra-compose-validate/state/compose_live_state\n")
                fh.write("K3S_STATE_DIR=/tmp/infra-compose-validate/state/k3s_live_state\n")
                fh.write(f"TARGET={self.target}\n")
            temp_env = Path(temp_name)
            env_file = temp_env
        args += ["--env-file", str(env_file)]
        result = subprocess.run(
            ["docker", "compose", *args, "config", "--quiet"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if temp_env is not None:
            temp_env.unlink(missing_ok=True)
        if result.returncode != 0:
            self.error(f"docker compose config failed for {self.target}:")
            print(result.stdout, file=sys.stderr)

    # ---- lint / docs -----------------------------------------------------

    def check_shell_yaml(self) -> None:
        if shutil.which("shellcheck"):
            files = sorted(
                str(p)
                for base in (ROOT / "scripts", ROOT / "targets")
                for p in base.rglob("*.sh")
            )
            if files and subprocess.run(["shellcheck", *files]).returncode != 0:
                self.error("shellcheck failed")
        if shutil.which("yamllint"):
            files = []
            for base in (ROOT / "targets",):
                for current, dirs, names in os.walk(base):
                    dirs[:] = [d for d in dirs if d not in ("templates", "charts")]
                    for name in names:
                        if name.endswith((".yaml", ".yml")) and name != "compose.private.yaml":
                            files.append(str(Path(current) / name))
            files.sort()
            if files:
                result = subprocess.run(
                    ["yamllint", "-c", str(ROOT / ".yamllint"), *files],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                )
                if result.returncode != 0:
                    print(result.stdout, file=sys.stderr)
                    self.error("yamllint failed")

    def check_doc_links(self) -> None:
        if not shutil.which("python3"):
            return
        files = []
        docs_dir = ROOT / "docs"
        if docs_dir.exists():
            files.extend(p for p in docs_dir.rglob("*.md") if p.is_file())
        for rel in ("README.md", "AGENTS.md"):
            path = ROOT / rel
            if path.exists():
                files.append(path)
        files.extend(sorted(ROOT.glob("targets/*/README.md")))
        files.extend(sorted(ROOT.glob("targets/*/compose/README.md")))
        if (ROOT / ".agents").exists():
            files.extend(sorted((ROOT / ".agents").rglob("*.md")))
        files = sorted(set(files))

        def slug(text: str) -> str:
            text = re.sub(r"`([^`]*)`", r"\1", text.strip().lower())
            text = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", text)
            text = re.sub(r"[^\w\s-]", "", text)
            return re.sub(r"\s", "-", text)

        anchors = {}
        for path in files:
            seen: dict[str, int] = {}
            found = set()
            for line in path.read_text(encoding="utf-8").splitlines():
                match = re.match(r"^#{1,6}\s+(.*)", line)
                if match:
                    anchor = slug(match.group(1))
                    if anchor in seen:
                        seen[anchor] += 1
                        anchor = f"{anchor}-{seen[anchor]}"
                    else:
                        seen[anchor] = 0
                    found.add(anchor)
            anchors[path] = found

        link_re = re.compile(r"\[[^\]]*\]\(([^)]+)\)")
        code_re = re.compile(r"`([^`]+)`")
        for path in files:
            rel = path.relative_to(ROOT)
            text = path.read_text(encoding="utf-8")
            for match in link_re.finditer(text):
                raw = match.group(1).strip()
                if not raw or raw.startswith(("http://", "https://", "mailto:")):
                    continue
                target, _, frag = raw.partition("#")
                if not target:
                    if frag not in anchors.get(path, set()):
                        self.error(f"missing anchor in {rel}: {raw}")
                    continue
                target_path = (path.parent / target).resolve()
                if not target_path.exists():
                    self.error(f"broken doc link in {rel}: {raw}")
                elif frag and target_path.suffix == ".md" and frag not in anchors.get(target_path, set()):
                    self.error(f"missing anchor in {rel}: {raw}")
            if ".agents" in rel.parts:
                continue
            for match in code_re.finditer(text):
                span = match.group(1).strip().rstrip(".,;:")
                if not span.startswith(("targets/", "scripts/", "docs/", ".github/")):
                    continue
                if any(char in span for char in "*{}$<>") or " " in span:
                    continue
                target_path = ROOT / span.split("#", 1)[0]
                if not target_path.exists():
                    relpath = target_path.relative_to(ROOT).as_posix()
                    ignored = subprocess.run(
                        ["git", "-C", str(ROOT), "check-ignore", "-q", "--", relpath],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
                    if ignored.returncode != 0:
                        self.error(f"missing repo path in {rel}: {span}")
        adr_dir = docs_dir / "decisions"
        if adr_dir.exists():
            index = (adr_dir / "README.md").read_text(encoding="utf-8") if (adr_dir / "README.md").exists() else ""
            for adr in sorted(adr_dir.glob("[0-9][0-9][0-9][0-9]-*.md")):
                text = adr.read_text(encoding="utf-8")
                for marker in ("**Status:**", "## Context", "## Decision", "## Revisit trigger", "## References"):
                    if marker not in text:
                        self.error(f"ADR missing {marker}: {adr.relative_to(ROOT)}")
                if adr.name not in index:
                    self.error(f"ADR not linked from decisions index: {adr.relative_to(ROOT)}")

    # ---- entrypoint ------------------------------------------------------

    def run(self) -> bool:
        if subprocess.run(["bash", str(ROOT / "scripts" / "check-images.sh")]).returncode != 0:
            self.ok = False
        template_exists = self.template_dir.is_dir()
        config_exists = self.config_dir.is_dir()
        if template_exists and config_exists:
            self.check_config_files()
        elif template_exists:
            print(f"validate: config/{self.target} not present — skipping secret config checks (template only)", file=sys.stderr)
        self.check_global_config()
        if (self.target_dir / "chart").is_dir():
            self.check_values_ownership()
            self.check_d4ta_images()
            self.check_helm()
            self.check_chart_repos()
            self.check_resource_tiers()
        if (self.target_dir / "compose").is_dir():
            self.check_compose_mounts()
            self.check_compose_config()
        self.check_shell_yaml()
        self.check_doc_links()
        return self.ok


USAGE = """Usage: validate.sh <target>

Checks:
  - config/<target>/ mirrors config_template/ with no placeholders and complete keys
  - config/chart values ownership and D4TA ingress contract
  - compose config renders and config/ mounts exist
  - helm lint + template for the srv0 chart
  - PSA labels, app pod security, resource tiers, NO_PROXY coverage and Helm chart allowlist
  - image policy, shellcheck, yamllint and doc links
  - kubeconform schema validation when the binary is installed (CI)
"""


def main(argv: list[str]) -> int:
    if len(argv) > 1 and argv[1] in ("-h", "--help"):
        print(USAGE, end="")
        return 0
    if len(argv) < 2:
        print(USAGE, end="")
        return 1
    validator = Validator(argv[1])
    if validator.run():
        print(f"validate: OK ({validator.target})")
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
