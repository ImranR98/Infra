# 0003 — Ansible host provisioning

## Decision

Host provisioning is owned by Ansible playbooks and roles under `ansible/`:
base packages, Docker, state directories, Compose facts, K3s server/agent
setup, node prep and firewall, Kata runtime installation, vps0 hardening and
the Docker prune timer. Host-local bootstrap scripts were retired. Key
generation, kubeconfig unlock, runtime rendering and deployment helpers remain
operational tools.

The admin kubeconfig stays root-only; Ansible uses `become` and never
persists a user kubeconfig. Secrets remain in the target's gitignored config.

## Why

Shell installers duplicated host facts and made multi-host drift likely.
Standard Ansible modules and templates give idempotent convergence and a
single inventory/playbook entrypoint. The committed inventory contains only
logical `srv0` and `vps0` over SSH; real addresses/users, optional hosts
(`bigpc`, `rpi`), and non-default paths belong in a gitignored
`inventory/hosts.local.ini`. `pc`, `deck`, and local-only srv0 execution use
separate local inventories (`local-pc.ini`, `local-deck.ini`,
`local-srv0.ini`) because those connections do not use SSH.

## Revisit trigger

A target moves to an immutable image or a managed node pool.
