#!/usr/bin/env bash
# Runs ON THE PROXMOX HOST, fed over SSH by reconcile.sh; idempotent.
# Nightly backup of the GitOps runner and OpenBao, shown in the GUI under Datacenter > Backup.
set -euo pipefail
JOB=homelab-nightly
STORAGE="${1:-local}"
VMIDS="${2:-110,111}"
args=(--vmid "$VMIDS" --storage "$STORAGE" --schedule 02:30 --mode snapshot --compress zstd
      --prune-backups keep-daily=7,keep-weekly=4 --enabled 1)
if pvesh get "/cluster/backup/$JOB" >/dev/null 2>&1; then
  pvesh set "/cluster/backup/$JOB" "${args[@]}" >/dev/null
else
  pvesh create /cluster/backup --id "$JOB" "${args[@]}" >/dev/null
  echo "backup job $JOB created: CT $VMIDS nightly to storage $STORAGE"
fi
