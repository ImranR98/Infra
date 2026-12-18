# 0003 — Ansible host provisioning

## Decision

Host provisioning is two local Ansible roles under `ansible/`: `compose_host`
(base packages, Docker, state directories, Compose facts, vps0 hardening and
the Docker prune timer) and `k3s_host` (K3s server/agent setup, node prep,
firewall, labels, pinned deploy/validation tools from `versions.env`, Helm
plugins/repositories, and the Kata runtime helper). `k3s_host` depends on
`compose_host` because srv0 also runs the Compose sidecar.

Each host is provisioned by SSH'ing in and running the matching playbook
locally: `ansible-playbook k3s-host.yml --ask-become-pass` on K3s hosts or
`ansible-playbook compose-host.yml --ask-become-pass` on Compose hosts. There
is no inventory, no remote controller connection, and no SSH target config.
The playbooks derive the repo root from their own location and the target name
from the hostname; `-e target_name=...`/`-e my_uid=...`/`-e home_dir=...` can
override defaults. Run `scripts/bootstrap-ansible.sh` once per host before the
first playbook to install the latest `ansible-core` and the required collections
(Ansible cannot install itself). The old host bootstrap scripts were retired;
key generation, kubeconfig unlock, runtime rendering and deployment helpers
remain operational tools.

The admin kubeconfig stays root-only; Ansible uses `become` and never
persists a user kubeconfig. Secrets remain in the target's gitignored config.

## Why

This homelab is small and mostly single-host per role; a two-role local-run
setup is simpler and more suitable than maintaining inventories, SSH config,
or a central controller. Standard Ansible modules still provide idempotent
convergence.

## Revisit trigger

A target moves to an immutable image or a managed node pool.
