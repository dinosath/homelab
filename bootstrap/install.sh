#!/usr/bin/env bash
# One-command install. Run as root ON A PROXMOX VE HOST:
#
#   curl -fsSL https://raw.githubusercontent.com/dinosath/homelab/main/bootstrap/install.sh | bash
#   # or, with settings (all optional; see bootstrap/create-runner.sh for the rest):
#   curl -fsSL .../install.sh | BASE_DOMAIN=example.com CT_IP=192.168.1.160 bash
#
# It clones this repo (or uses the checkout it runs from), creates the GitOps runner LXC,
# runs the first reconcile (VMs, Talos, OpenBao, ArgoCD) and turns on the 10-minute
# reconcile timer. Safe to re-run: every step skips what already exists.
set -euo pipefail

REPO_URL="${REPO_URL:-https://github.com/dinosath/homelab.git}"
export HOMELAB_BRANCH="${HOMELAB_BRANCH:-main}"
CTID="${CTID:-110}"
export CTID
log() { printf '\n==> %s\n' "$*"; }
die() { printf 'install: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root on the Proxmox host"
command -v pct >/dev/null && command -v pveum >/dev/null || die "this is not a Proxmox VE host (no pct/pveum)"
[ -s /root/.ssh/authorized_keys ] || die "add your SSH public key to /root/.ssh/authorized_keys first: the runner and VMs trust those keys"

if ! command -v jq >/dev/null || ! command -v git >/dev/null; then
  log "Installing jq and git"
  apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq jq git >/dev/null
fi

# Use the checkout this file is in; otherwise (curl | bash) clone one.
src=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  src="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  [ -x "$src/bootstrap/create-runner.sh" ] || src=""
fi
if [ -z "$src" ]; then
  src=/root/homelab
  if [ -d "$src/.git" ]; then
    git -C "$src" fetch -q origin "$HOMELAB_BRANCH" && git -C "$src" checkout -q "$HOMELAB_BRANCH" \
      && git -C "$src" merge -q --ff-only "origin/$HOMELAB_BRANCH" || die "can't update $src; fix it or move it aside"
  else
    log "Cloning $REPO_URL ($HOMELAB_BRANCH) into $src"
    git clone -q --branch "$HOMELAB_BRANCH" "$REPO_URL" "$src"
  fi
fi

log "1/3 GitOps runner (CT $CTID)"
"$src/bootstrap/create-runner.sh"

log "2/3 First reconcile: VMs, Talos, OpenBao, ArgoCD (10 to 30 minutes)"
rc=0
pct exec "$CTID" -- bash -lc 'cd /opt/homelab && /root/.local/bin/mise run reconcile' || rc=$?
case "$rc" in
  0) ;;
  2) die "the plan would destroy or replace something, so nothing was applied. Read /opt/homelab/terraform/plan.log in CT $CTID" ;;
  *) die "reconcile failed (exit $rc). Fix what it printed above and re-run this script: finished steps are skipped" ;;
esac

log "3/3 Reconcile every 10 minutes"
pct exec "$CTID" -- systemctl enable --now homelab-reconcile.timer

host_ip=$(hostname -I | awk '{print $1}')
cat <<MSG

Homelab installed. From now on, a push to $HOMELAB_BRANCH is applied within 10 minutes.

What only you can do (OpenBao UI: https://$host_ip:8200/ui/):
  - Root token for the first login: pct exec $CTID -- jq -r .root_token /etc/homelab/openbao-init.json
  - App secrets (Grafana, Seafile, ...):   README, "OpenBao: backup and restore"
  - Remote access + SSO (NetBird token):   README, "Remote access over NetBird"
  - Off-site encrypted backup:             README, "Off-site backup"
  - Store the seal key and init file in Bitwarden too (README, "Back up").
MSG
