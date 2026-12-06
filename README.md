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
│    OpenBao          │                                       │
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
│       │   ├── openbao/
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

Then bootstrap OpenBao and store app secrets ([GETTING-STARTED.md](docs/GETTING-STARTED.md) Step 6).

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

## Backing up and restoring OpenBao

OpenBao needs **three things**. The key and init file alone restore nothing: your secrets are in
the data volume, and **nothing backs that up automatically**.

| What | Where | Why |
|---|---|---|
| Data | PVC `openbao/data-openbao-0` (Longhorn) | the secrets, encrypted |
| Seal key | runner: `/etc/homelab/openbao-seal.key` | decrypts the data (auto-unseal) |
| Init file | runner: `/etc/homelab/openbao-init.json` | recovery keys and root token |

All commands below run **inside the runner** (Proxmox shell: `pct enter 110`), after:

```bash
cd /opt/homelab
export PATH=/root/.local/bin:$PATH MISE_DISABLE_TOOLS=ansible,pipx
k() { mise exec -- kubectl "$@"; }
```

### Back up

Do this after adding or changing secrets. Keep the three files **off this machine**, and keep the
seal key apart from the data archive (together they open everything).

```bash
(umask 077; k -n openbao exec openbao-0 -- \
  tar -C /openbao/data --exclude=./lost+found -czf - . > /root/openbao-data-$(date +%F).tgz)
base64 /etc/homelab/openbao-seal.key      # store in your password manager
cat /etc/homelab/openbao-init.json        # store in your password manager
```

The archive is a copy of a live file store: don't write secrets while it runs.

### Restore

Which case are you in?

- **A pod or node restarted:** nothing to do, it unseals itself.
- **The runner was lost:** restore CT 110 from a Proxmox backup. If you build a new one, put the
  seal key back **before its first reconcile**, or it generates a different key and replaces the
  cluster's Secret (the new runner also has no OpenTofu state for the existing VMs):
  ```bash
  mkdir -p /etc/homelab
  (umask 077; echo '<base64 seal key>' | base64 -d > /etc/homelab/openbao-seal.key)
  ```
- **The cluster or the data volume was lost** (for example `mise run rebuild`): follow the steps
  below with your data archive.

1. Stop the reconcile timer, and check the seal key on the runner is the one the archive was made with:
   ```bash
   systemctl stop homelab-reconcile.timer
   base64 /etc/homelab/openbao-seal.key      # compare with your saved copy
   ```
2. Wait until ArgoCD has created OpenBao (`k -n openbao get pvc data-openbao-0`), then pause
   auto-sync so it doesn't scale OpenBao back up, and stop it:
   ```bash
   k -n argocd patch application app-of-apps --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
   k -n argocd patch application openbao     --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
   k -n openbao scale statefulset openbao --replicas=0
   k -n openbao wait --for=delete pod/openbao-0 --timeout=120s
   ```
3. Unpack the archive into the volume with a temporary pod. This **replaces** what is there:
   ```bash
   cat <<'EOF' | k apply -f -
   apiVersion: v1
   kind: Pod
   metadata: {name: openbao-restore, namespace: openbao}
   spec:
     restartPolicy: Never
     securityContext: {runAsUser: 100, runAsGroup: 1000, fsGroup: 1000, runAsNonRoot: true}
     containers:
       - name: restore
         image: quay.io/openbao/openbao:2.5.5   # same version as the StatefulSet
         command: ["sleep", "900"]
         volumeMounts: [{name: data, mountPath: /openbao/data}]
     volumes:
       - name: data
         persistentVolumeClaim: {claimName: data-openbao-0}
   EOF
   k -n openbao wait --for=condition=Ready pod/openbao-restore --timeout=120s
   k -n openbao exec openbao-restore -- sh -c 'rm -rf /openbao/data/auth /openbao/data/core /openbao/data/logical /openbao/data/sys'
   k -n openbao exec -i openbao-restore -- tar -C /openbao/data -xzf - < /root/openbao-data-YYYY-MM-DD.tgz
   k -n openbao delete pod openbao-restore
   ```
4. Start OpenBao, turn auto-sync and the timer back on:
   ```bash
   k -n openbao scale statefulset openbao --replicas=1
   mise run sync                              # restores app-of-apps, which restores openbao
   systemctl start homelab-reconcile.timer
   ```
5. Check: `Initialized true`, `Sealed false`, then `k get externalsecrets -A`.
   ```bash
   k -n openbao exec openbao-0 -- env VAULT_ADDR=http://127.0.0.1:8200 bao status
   ```
6. Put the init file that belongs to this data back at `/etc/homelab/openbao-init.json` (a rebuilt
   cluster does not create a new one), and `touch /etc/homelab/openbao-setup.done`.

**No data archive?** The secrets are gone. To start over with an empty OpenBao, move the old
`openbao-init.json` aside, delete `/etc/homelab/openbao-setup.done`, and run `mise run reconcile`:
it initialises a new instance (new recovery keys and root token), then re-add your secrets.

*Tested:* a backup made this way, restored into a scratch pod with the same seal key, came up
initialised and unsealed. The in-place steps 2–4 have not been rehearsed on the live volume.

## Design Principles

1. **Everything is code.** No clicking in UIs to configure things.
2. **GitOps for K8s.** ArgoCD watches this repo. Push a commit, cluster converges.
3. **Standard nodes.** k3s runs on Ubuntu 24.04 — SSH in, upgrade packages, inspect logs.
4. **MVP first.** Ship the essentials, defer the rest (see `docs/FUTURE.md`).
5. **Wrapper charts everywhere.** Consistent pattern for every app.
