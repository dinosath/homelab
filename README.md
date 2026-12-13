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

OpenBao runs **outside the cluster**, in its own LXC (**CT 111**), so rebuilding
the Talos cluster doesn't touch your secrets. The GitOps runner installs and configures it
(`terraform/openbao/`, `bootstrap/openbao.sh`); it unseals itself after every restart.

CT 111 has no address on your LAN. It sits on a private bridge (`vmbr1`, `10.10.10.2`), and the
Proxmox host forwards its own **port 8200** to it (`bootstrap/host-network.sh`). Use
`https://<proxmox-host>:8200`.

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

The UI is at `https://192.168.1.150:8200` (certificate from the private CA above).

### Remote access over NetBird

`<node>` and `<base_domain>` are `TF_VAR_proxmox_node` and `TF_VAR_base_domain` in the runner's
`/etc/homelab/env` (see `.env.example`). Beyond those, you only supply a **NetBird API token**:

1. NetBird dashboard: create a service user (admin role) and an access token for it.
2. OpenBao UI (`https://192.168.1.150:8200/ui/`): in the `secret/` engine create a secret with path
   `runner/netbird` and key `token`.
3. Within 10 minutes the runner applies `terraform/netbird/`.

That gives you **`https://vault.<node>.nb.<base_domain>`** through the NetBird reverse
proxy. The name is public, so NetBird SSO is required first (any user of your NetBird account;
narrow with `vault_sso_group_ids`), then OpenBao's login. Devices you add to the `openbao-users` group can
also reach port 8200 of the host over NetBird. The custom domain must
already be set up in your NetBird account, and no service for that name may exist yet.

External Secrets cannot read `secret/runner/*`, so apps never see the token.

#### Agent VMs for Paperclip

Paperclip on the cloud-iac VPS runs its agents on the agent VMs over SSH, through NetBird.
With the token above, the runner also creates (`terraform/netbird/paperclip.tf`) the groups
`paperclip-agents` and `paperclip-control`, a policy that lets only `paperclip-control` reach
`paperclip-agents` on TCP 22, and two setup keys. It then joins every agent VM to NetBird
(`bootstrap/netbird-agent.sh`, over SSH as `debian`) with the agent key, so they land in
`paperclip-agents`. Nothing to do by hand on the VMs.

The VPS joins once, by hand, with the one-off key (valid 30 days):

```bash
# on the runner
cd /opt/homelab && /root/.local/bin/mise exec -- tofu -chdir=terraform/netbird output -raw paperclip_control_setup_key
# on the VPS
curl -fsSL https://pkgs.netbird.io/install.sh | sh
sudo netbird up --setup-key <key>
```

Then `netbird status -d` on agent-1 (or the peer list in the dashboard) gives its `100.x`
address, the `PAPERCLIP_HOME_LAB_HOST` secret in cloud-iac. NetBird's default `All` policy
lets every peer reach every other one; disable or narrow it in the dashboard if you want
the agents reachable from the VPS only.

#### Your own access to the agent VMs: SSH, KDE desktop, Claude Code, Codex, OpenCode

Every agent VM (narrow it with `agent_workstations` in `terraform/variables.tf`) gets, from the
runner on every reconcile (`bootstrap/agent-workstation.sh`): a KDE Plasma desktop on VNC port
**5901** that only accepts connections over NetBird (an nftables rule drops 5901 on every
other interface), the NetBird client, Claude Code, the OpenAI Codex CLI, OpenCode, common
agent dependencies (git, gh, build-essential, Python with pip/venv/pipx, Node/npm, ripgrep,
fd, jq, Docker with compose, Firefox), and every key in `ssh_public_keys` in `debian`'s
`authorized_keys` (also on VMs created before the key was added). The first run on a VM
installs Plasma and takes several minutes.

`terraform/netbird/agent-access.tf` lets two groups reach the agent VMs on TCP 22 and 5901:
`agent-users`, which holds every device of the listed NetBird users and picks up a new device
within 10 minutes, and `agent-users-manual`, for any other device you add in the dashboard.
List the users in OpenBao: secret `runner/netbird` (the one holding `token`), key
`agent_user_emails`, comma-separated NetBird login emails.

The VNC password is created by the runner in OpenBao: `secret/runner/agent-vnc`, key
`password` (VNC uses its first 8 characters). Change it there to rotate it; the VMs follow on
the next reconcile.

**Claude Code and Codex sign-in.** The Google sign-in itself happens in a browser and can't be
scripted, but each tool supports signing in once on your own computer and handing the
result to another machine. Put the results in OpenBao, secret `runner/agent-ai`:

- `claude_oauth_token`: run `claude setup-token` on your computer (browser, Google SSO),
  paste the token it prints. It is valid for a year; the VMs get it as
  `CLAUDE_CODE_OAUTH_TOKEN` (in `~/.agent-env`, sourced by `~/.bashrc`). Replace it to
  rotate; delete the key to sign the VMs out.
- `codex_auth_json`: run `codex login` on your computer (browser, Google SSO), paste the
  contents of `~/.codex/auth.json`. The runner writes it to the VM only if the VM has no
  `~/.codex/auth.json` yet, since Codex refreshes that file itself. Codex rotates its refresh
  token, so a copy also used on your computer can sign one of them out; if that happens, run
  `codex login --device-auth` on the VM once instead (prints a code to enter in any browser).

OpenCode signs in with `opencode auth login` on the VM (it can reuse a Claude or ChatGPT
account). Claude Code updates itself; update the others with
`sudo npm install -g @openai/codex@latest opencode-ai@latest`.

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
