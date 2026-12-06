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
| Runner LXC | `bootstrap/create-runner.sh` | run once on the Proxmox host |
| VMs, Talos config, bootstrap, Cilium | `terraform/` | runner: `bootstrap/reconcile.sh` |
| Cluster apps | `kubernetes/apps/` | ArgoCD (app-of-apps) |

## Addresses and IDs

| What | ID | IP |
|------|----|----|
| gitops-runner (LXC) | 110 | 192.168.1.160 |
| talos-cp-1 | 120 | 192.168.1.171 (Kubernetes API) |
| talos-worker-1/2 | 121/122 | 192.168.1.172/.173 |
| agent-1/2 | 130/131 | 192.168.1.181/.182 (user `debian`) |
| MetalLB pool | | 192.168.1.200-250 |

All overridable in `terraform/variables.tf` (`talos_*_ips`, `agent_ips`, ...). Set
`agent_ips = []` for no agent VMs. VMID 100 is left to whatever else runs on the host.

## Bootstrapping from nothing

On the Proxmox host, in a checkout of this repo:

```bash
apt install jq
bootstrap/create-runner.sh          # LXC, toolchain, API token, SSH key, /etc/homelab/env
pct exec 110 -- bash -lc 'cd /opt/homelab && mise run reconcile'     # first apply
pct exec 110 -- systemctl enable --now homelab-reconcile.timer       # then every 10 min
```

The runner holds a Proxmox API token (`root@pam!gitops`, no privilege separation) and an
SSH key authorised on the host: it can do anything on the host. Keep the LXC private.
`/etc/homelab/env` is the only place the secret lives.

## What `reconcile` does

1. `git fetch` + fast-forward to `origin/$HOMELAB_BRANCH` (default `main`).
2. `tofu plan`. No changes: stop. Changes: apply, **unless the plan destroys or replaces
   anything** — then it refuses and exits 2. Read `terraform/plan.log`, then
   `touch /etc/homelab/allow-destroy`; the next run applies once and removes the flag.
3. Write `~/.kube/homelab.yaml` and `~/.talos/homelab.yaml`; install ArgoCD with
   `mise run gitops` if the cluster has none.

State (`terraform/terraform.tfstate`, includes the Talos secrets) lives on the runner and
is protected only by Proxmox backups of CT 110: add it to your backup job.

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

## OpenBao auto-unseal

OpenBao uses a static seal so it unseals itself after every restart. The 32-byte key is
created by the runner on its first reconcile at `/etc/homelab/openbao-seal.key` (mode 600),
never printed and never in Git. Each reconcile applies it to the cluster as Secret
`openbao/openbao-seal-key`, which the chart mounts (`kubernetes/apps/infrastructure/openbao`).
The runner never overwrites an existing key. **Keep an offline copy**: the key is inside the
runner's backups, and losing it makes every OpenBao secret unreadable.

### Initialisation

The first reconcile after OpenBao is up runs `bootstrap/openbao-init.sh`: `bao operator init`
(3 recovery shares, threshold 2), then kv v2 at `secret/`, Kubernetes auth and the External
Secrets policy and role. The recovery keys and root token go straight into
`/etc/homelab/openbao-init.json` (mode 600) and are never printed. Copy that file to a
password manager, then store app secrets with `bao kv put secret/<app> ...` (root token from
the file). The script is idempotent and refuses to overwrite an existing init file.

## Branch

The runner follows `main` by default (`HOMELAB_BRANCH` in `/etc/homelab/env`). ArgoCD's
Applications also track `main`, so the first reconcile from `main` installs ArgoCD. Set
`HOMELAB_BRANCH` to another branch to test changes: the runner then applies infrastructure
from that branch but skips the ArgoCD bootstrap.
