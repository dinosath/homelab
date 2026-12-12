# Talos + GitOps on Proxmox

Everything below is driven from this repo. Two reconcilers, one source of truth:

```
 GitHub (dinosath/homelab, branch main)
        │ pull every 10 min (homelab-reconcile.timer)             │ ArgoCD (in-cluster)
        ▼                                                         ▼
 ┌──────────────────────────── Proxmox VE ─────────────────────────────────────────┐
 │  LXC 110 gitops-runner   ──tofu apply──►  VMs 120-122 Talos (1 CP + 2 workers)    │
 │  Debian 13, 2C/2G         (bpg/proxmox,    VMs 130-131 agent-N (Debian 13 cloud)  │
 │  mise, tofu, talosctl,     siderolabs/talos, Cilium via helm)  ──► Kubernetes ──► apps
 │  kubectl, helm                                                                    │
 └───────────────────────────────────────────────────────────────────────────────────┘
```

| Layer | Declared in | Reconciled by |
|-------|-------------|---------------|
| Runner LXC | `ansible/playbooks/install.yml` (`mise run install`) | run once on the Proxmox host |
| Runner's own setup | `ansible/playbooks/runner.yml` (`mise run runner-setup`) | runner: every reconcile |
| VMs, Talos config, bootstrap, Cilium | `terraform/` | runner: `mise run reconcile` (`ansible/playbooks/reconcile.yml`) |
| Cluster apps | `kubernetes/apps/` | ArgoCD (app-of-apps) |

## Addresses and IDs

| What | ID | IP |
|------|----|----|
| gitops-runner (LXC) | 110 | 192.168.1.160 |
| openbao (LXC) | 111 | 10.10.10.2 (private; host port 8200) |
| talos-cp-1 | 120 | 192.168.1.171 (Kubernetes API) |
| talos-worker-1/2 | 121/122 | 192.168.1.172/.173 |
| agent-1/2 | 130/131 | 192.168.1.181/.182 (user `debian`) |
| MetalLB pool | | 192.168.1.200-250 |

All overridable in `terraform/variables.tf` (`talos_*_ips`, `agent_ips`, ...). Set
`agent_ips = []` for no agent VMs. VMID 100 is left to whatever else runs on the host.

## Bootstrapping from nothing

On the Proxmox host, as root, one command (your SSH key must be in `/root/.ssh/authorized_keys`):

```bash
curl -fsSL https://raw.githubusercontent.com/dinosath/homelab/main/bootstrap/install.sh | sh
# settings go in front of `sh`, e.g. BASE_DOMAIN=example.com CT_IP=192.168.1.160
```

`bootstrap/install.sh` only installs git and mise and clones the repo to `/root/homelab`; then it runs
`mise run install`, the Ansible playbook `ansible/playbooks/install.yml`. From a checkout you
already have, run `mise run install` yourself. The playbook is safe to re-run: it creates the runner
LXC, gives it this checkout (as a git bundle, so unpushed commits work), installs mise and runs
`mise run runner-setup` inside it, creates the API token and `/etc/homelab/env`, runs the first
reconcile and turns on the 10-minute timer. Settings (all optional): `CTID`, `CT_IP`, `CT_GW`,
`CT_BRIDGE`, `CT_STORAGE`, `CT_TEMPLATE`, `TOKEN_USER`, `TOKEN_ID`, `PVE_NODE`, `PVE_URL`,
`HOMELAB_BRANCH`, `REPO_URL`, `BASE_DOMAIN`.

The runner holds a Proxmox API token (`root@pam!gitops`, no privilege separation) and an
SSH key authorised on the host: it can do anything on the host. Keep the LXC private.
`/etc/homelab/env` is the only place the secret lives.

## What `reconcile` does

`mise run reconcile` runs `ansible/playbooks/pull.yml`, then `ansible/playbooks/reconcile.yml`:

1. `git fetch` + fast-forward to `origin/$HOMELAB_BRANCH` (default `main`), then the runner's own
   setup (`runner.yml`: packages, systemd units, timers).
2. `tofu plan` of `terraform/`. Changes: apply, **unless the plan destroys or replaces
   anything**; then the run fails. Read `terraform/plan.log`, then
   `touch /etc/homelab/allow-destroy`; the next run applies once and removes the flag.
3. Write `~/.kube/homelab.yaml` and `~/.talos/homelab.yaml`; apply `terraform/openbao` (never destroys).
4. Proxmox host: NAT and port 8200 forward for OpenBao; then OpenBao itself (`bootstrap/openbao.sh`).
5. With a NetBird token in OpenBao: `terraform/netbird`, then every agent VM joins NetBird.
6. Google login (`google-login.yml`); ArgoCD with `mise run gitops` if the cluster has none.

Steps 1 and 4 to 6 report a failure and carry on; the next run retries. `mise run doctor` on
the runner shows the last run, backups, OpenBao and the manual steps still open.

State (`terraform/terraform.tfstate`, includes the Talos secrets) lives on the runner. Proxmox
backups of CT 110 cover it, and so does the nightly encrypted off-site backup (README, "Off-site backup").

## Day-2

```bash
pct exec 110 -- bash -lc 'cd /opt/homelab && mise run status'
pct enter 110     # then: export TALOSCONFIG=~/.talos/homelab.yaml; talosctl health
```

- **Add a worker/agent:** add an IP to `talos_worker_ips` / `agent_ips`, push, wait.
- **Upgrade Talos:** bump `talos_version` (the factory installer image changes), then
  `talosctl upgrade --image factory.talos.dev/nocloud-installer/<schematic>:<version> -n <ip>`
  one node at a time. VM disks are never replaced (`ignore_changes` on the image).
- **Longhorn on Talos:** the image carries `iscsi-tools` and `util-linux-tools`, and each worker has a
  second 100 GB disk mounted at `/var/mnt/longhorn` (`UserVolumeConfig`). Longhorn stays off the
  control plane (default taint). Talos' default Pod Security is relaxed to `privileged`.
- **CNI:** Cilium (no kube-proxy replacement) is installed by OpenTofu because nodes are
  NotReady without one. It also enforces the repo's NetworkPolicies.

## OpenBao

Its own LXC (CT 111, 10.10.10.2 on the private bridge vmbr1) with its own OpenTofu state (`terraform/openbao/`,
`prevent_destroy`), so `mise run rebuild` never touches it. Each reconcile runs
`bootstrap/openbao.sh`: pinned package, TLS from a CA kept on the runner, static-seal
auto-unseal, one-time `operator init` into `/etc/homelab/openbao-init.json`, and Kubernetes
auth for the current cluster. External Secrets reaches it through the host, at `https://192.168.1.150:8200`.
Backup and restore: README, "OpenBao: backup and restore".

## Branch

The runner follows `main` by default (`HOMELAB_BRANCH` in `/etc/homelab/env`). ArgoCD's
Applications also track `main`, so the first reconcile from `main` installs ArgoCD. Set
`HOMELAB_BRANCH` to another branch to test changes: the runner then applies infrastructure
from that branch but skips the ArgoCD bootstrap.
