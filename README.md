# 🏠 Homelab — Proxmox + Talos + GitOps

Infrastructure-as-code managed homelab. Single mini PC today, multi-node tomorrow.

## What This Repo Deploys

```
┌─────────────────────────────────────────────────────────────┐
│                    PROXMOX VE (bare metal)                   │
│                                                             │
│  ┌──────────┐  ┌──────────┐  ┌──────────┐                  │
│  │ talos-cp │  │ talos-w1 │  │ talos-w2 │                  │
│  │  2C/4G   │  │  2C/8G   │  │  2C/8G   │                  │
│  └────┬─────┘  └────┬─────┘  └────┬─────┘                  │
│       └─────────────┼─────────────┘                         │
│              ┌──────┴──────┐                                │
│              │  Kubernetes │                                │
│              └──────┬──────┘                                │
│                     │                                       │
│    Infrastructure   │   Workloads                           │
│    ─────────────    │   ─────────                           │
│    MetalLB          │   Seafile                             │
│    Traefik          │   Hermes Agent (Signal)               │
│    cert-manager     │                                       │
│    Longhorn         │                                       │
│    AdGuard Home     │                                       │
│    (OpenBao: LXC)   │                                       │
│    Ext. Secrets     │                                       │
│    Prometheus +     │                                       │
│      Grafana        │                                       │
│    Tailscale        │                                       │
│    Ingress auth     │                                       │
└─────────────────────────────────────────────────────────────┘

        ▲ All managed by ArgoCD (GitOps)
        │ All apps use the wrapper Helm chart pattern
   ┌────┴────┐
   │ This    │
   │ Git Repo│
   └─────────┘
```

## Resource Budget

| VM             | CPU | RAM   | Disk   | Purpose               |
|----------------|-----|-------|--------|-----------------------|
| talos-cp-1     | 2   | 4 GB  | 20 GB  | K8s control plane     |
| talos-worker-1 | 4   | 8 GB  | 60 GB  | K8s worker + Longhorn |
| talos-worker-2 | 4   | 8 GB  | 60 GB  | K8s worker + Longhorn |
| agent-1, agent-2 | 4 each | 8 GB each | 60 GB each | Debian 13 agent VMs |
| gitops-runner (LXC) | 2 | 2 GB | 16 GB | Reconciles Proxmox from Git |
| openbao (LXC) | 1 | 1 GB | 8 GB | Secrets store |

**Start with [docs/TALOS-GITOPS.md](docs/TALOS-GITOPS.md)**: the runner, the reconcile loop and
the bootstrap steps. Parts of the older docs below still describe the k3s/Ubuntu layout.

## Repository Structure

```
homelab/
├── README.md                  ← You are here
├── mise.toml                  ← Task runner & tool versions
│
├── terraform/                 ← VM provisioning on Proxmox
│   ├── main.tf
│   ├── variables.tf
│   ├── k3s-vms.tf
│   ├── terraform.tfvars.example
│   └── outputs.tf
│
├── ansible/                   ← k3s install + Proxmox host config
│   ├── inventory.yml
│   └── playbooks/
│       ├── k3s.yml
│       ├── k3s-upgrade.yml
│       └── proxmox.yml
│
├── kubernetes/                ← GitOps manifests (wrapper charts)
│   └── apps/
│       ├── app-of-apps.yaml
│       ├── infrastructure/
│       │   ├── argocd/        ← kustomization.yaml: ArgoCD manages itself
│       │   ├── metallb/       ← Chart.yaml + values.yaml + templates/
│       │   ├── traefik/
│       │   ├── cert-manager/
│       │   ├── longhorn/
│       │   ├── prometheus-stack/
│       │   ├── adguard-home/
│       │   ├── external-secrets/
│       │   ├── tailscale/
│       │   └── ingress-auth/  ← shared login for admin UIs
│       └── workloads/
│           ├── seafile/
│           └── hermes/        ← Hermes Agent + signal-cli sidecar
│
├── .github/
│   └── workflows/
│       └── renovate-approve.yml
│
└── docs/
    ├── GETTING-STARTED.md     ← Start here
    ├── WRAPPER-CHARTS.md      ← How the Helm pattern works
    └── FUTURE.md              ← Backlog of deferred features
```

## Quick Start

> **Full walkthrough:** [docs/GETTING-STARTED.md](docs/GETTING-STARTED.md)

```bash
# One-time setup: copy and fill in the gitignored config
cp .env.example .env                                            # Proxmox URL, API token, node
cp terraform/terraform.tfvars.example terraform/terraform.tfvars  # IPs, SSH key, storage

mise run infra          # Phase 1: provision VMs on Proxmox (asks before destroying anything)
mise run k3s-install    # Phase 2: install k3s, write ~/.kube/homelab.yaml (mise sets KUBECONFIG)
mise run gitops         # Phase 3: install ArgoCD, app-of-apps and the ArgoCD Ingress
mise run configure      # Phase 4: configure the Proxmox host
```

Then store app secrets in OpenBao (see "OpenBao: backup and restore" below).

Or run everything at once:

```bash
mise run all
```

`mise run all` is safe to re-run: it never destroys VMs, and `infra` stops to ask if a plan
would destroy or replace one. To wipe everything and start over (all VM and Longhorn data is
lost), run `mise run rebuild` and type the cluster name when asked.

## Wrapper Chart Pattern

Every app in `kubernetes/apps/` is a **wrapper Helm chart** that pulls in an upstream
chart as a dependency. This gives you a place to pin versions, override values, and add
your own templates (Ingress, Secrets, ConfigMaps) alongside the upstream chart.

See [docs/WRAPPER-CHARTS.md](docs/WRAPPER-CHARTS.md) for a full explanation.

## OpenBao: backup and restore

OpenBao runs **outside the cluster**, in its own LXC (**CT 111**, `192.168.1.161`), so rebuilding
the Talos cluster doesn't touch your secrets. The GitOps runner installs and configures it
(`terraform/openbao/`, `bootstrap/openbao.sh`); it unseals itself after every restart.

| What | Where |
|---|---|
| Data (encrypted) | CT 111: `/var/lib/openbao/data` |
| Seal key | runner `/etc/homelab/openbao-seal.key`, copied to CT 111 `/etc/openbao/seal.key` |
| Recovery keys + root token | runner `/etc/homelab/openbao-init.json` |
| TLS CA | runner `/etc/homelab/openbao-tls/` |

**Adding secrets** (from the runner, `pct enter 110`):

```bash
cat /etc/homelab/openbao-init.json   # root token
cd /opt/homelab && /root/.local/bin/mise run vault-shell
bao login                            # paste the token
bao kv put secret/grafana admin_user=admin admin_password=...
```

The UI is at `https://192.168.1.161:8200` (certificate from the private CA above).

### Remote access over NetBird

`terraform/netbird/` gives OpenBao two ways in. The first is a URL,
**`https://vault.deskminix300.homelab.nb.dinosath.dev`**, served by the NetBird reverse proxy: the
name is public, but NetBird SSO is required and only users in the `openbao-users` group pass (then
OpenBao's own login). The second is direct access from your NetBird devices:
a Network with `192.168.1.161/32`, the Proxmox host as routing peer, and a policy that lets the
`openbao-users` group reach TCP 8200. The runner applies it once it has a NetBird API token:

1. NetBird dashboard: create a service user (admin role) and an access token for it.
2. On the runner (`pct enter 110`), store it without it reaching shell history:
   ```bash
   read -rsp "NetBird token: " t; echo; echo "TF_VAR_netbird_token=$t" >> /etc/homelab/env; unset t
   ```
3. Wait for the next reconcile (10 minutes) or run `mise run reconcile`.
4. In the dashboard, add your **user** (for the URL) and your devices (for direct access) to the
   `openbao-users` group.

The custom domain must already be set up and validated in your NetBird account.

Then open `https://192.168.1.161:8200`. Trust the CA from `/etc/homelab/openbao-tls/ca.crt` to
avoid the certificate warning.

### Back up

On the **Proxmox host**. Nothing does this automatically.

```bash
vzdump 111 --mode snapshot --compress zstd --storage local   # OpenBao: data and seal key
vzdump 110 --mode snapshot --compress zstd --storage local   # runner: keys, init file, state
```

A backup of CT 111 holds the data **and** the key that opens it: protect it like the secrets
themselves. Copy backups off this machine, and keep the seal key and init file in a password
manager (`base64 /etc/homelab/openbao-seal.key` on the runner).

### Restore

- **CT or pod restarted:** nothing to do.
- **Cluster rebuilt or lost:** nothing to restore. The next reconcile re-wires Kubernetes auth for
  the new cluster (needs the root token in `openbao-init.json`).
- **OpenBao LXC lost, you have its backup** (Proxmox host):
  ```bash
  pct restore 111 /var/lib/vz/dump/vzdump-lxc-111-<date>.tar.zst --storage local-lvm
  pct start 111
  ```
  If CT 111 still exists but is broken, `pct stop 111 && pct destroy 111` first.
- **Runner lost:** restore CT 110 from its backup. If you build a new one instead, put the seal
  key and init file back in `/etc/homelab/` **before the first reconcile**:
  ```bash
  mkdir -p /etc/homelab
  (umask 077; echo '<base64 seal key>' | base64 -d > /etc/homelab/openbao-seal.key)
  ```
  The runner refuses to replace the key of an OpenBao that holds data. A new runner also has no
  OpenTofu state, so import or restore that before letting it apply.
- **No backup of the data:** the secrets are gone. Remove CT 111 and `terraform/openbao/terraform.tfstate`
  on the runner, move `openbao-init.json` aside, and run `mise run reconcile` for an empty OpenBao.

Check afterwards: `bao status` (in `vault-shell`) shows `Initialized true`, `Sealed false`.

## Design Principles

1. **Everything is code.** No clicking in UIs to configure things.
2. **GitOps for K8s.** ArgoCD watches this repo. Push a commit, cluster converges.
3. **Standard nodes.** k3s runs on Ubuntu 24.04 — SSH in, upgrade packages, inspect logs.
4. **MVP first.** Ship the essentials, defer the rest (see `docs/FUTURE.md`).
5. **Wrapper charts everywhere.** Consistent pattern for every app.
