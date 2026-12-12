#!/usr/bin/env bash
# Nightly encrypted off-site copy of what a rebuild from scratch needs. Runs on the GitOps
# runner (CT 110) from homelab-offsite-backup.timer, or by hand: `mise run backup-offsite`.
#
# One archive, encrypted with age to a PUBLIC key (the runner can't decrypt it), uploaded
# with rclone (Google Drive by default; any rclone remote works). It holds:
#   - runner: /etc/homelab (env with the Proxmox token, OpenBao seal key, init file with the
#     root token and recovery keys, TLS CA), the runner's SSH key, every OpenTofu state
#     (Talos secrets, NetBird setup keys)
#   - Proxmox host: the PBS encryption key(s) /etc/pve/priv/storage/*.enc, without which the
#     encrypted VM backups on PBS can't be read
#   - OpenBao (CT 111): /var/lib/openbao/data, copied while it runs (file storage backend)
#
# Settings: OpenBao secret `secret/runner/backup` (External Secrets can't read secret/runner/*):
#   age_recipient   age public key(s), `age1...`, one per line (private keys live in Bitwarden
#                   and offline, never here)
#   rclone_conf     an rclone config file holding the remote below
#   remote          rclone destination, e.g. `gdrive:homelab-backups`
#   keep_days       optional, default 90: older archives in `remote` are deleted
#   ping_url        optional: a healthchecks.io-style URL, pinged on success and on /fail
# Missing age_recipient, rclone_conf or remote: nothing to do, exit 0.
# Never prints a secret value. Plaintext only ever exists in a 0700 temp dir on the runner,
# which already holds all of it.
set -euo pipefail
cd "$(dirname "$0")/.."
log() { printf '%s offsite-backup: %s\n' "$(date -Is)" "$*"; }

exec 8>/run/lock/homelab-offsite-backup.lock
flock -n 8 || { log "another run is in progress"; exit 0; }

. bootstrap/lib-openbao.sh

recipient=$(openbao_field runner/backup age_recipient)
remote=$(openbao_field runner/backup remote)
keep_days=$(openbao_field runner/backup keep_days)
ping_url=$(openbao_field runner/backup ping_url)
if [ -z "$recipient" ] || [ -z "$remote" ]; then
  log "not configured (secret/runner/backup needs age_recipient, rclone_conf, remote): skipping"
  exit 0
fi
if grep -v '^age1' <<<"$recipient" | grep -q .; then
  log "age_recipient must hold only age public keys (age1...), one per line"; exit 1
fi
case "${keep_days:-90}" in ''|*[!0-9]*) log "keep_days must be a number of days"; exit 1 ;; esac

ping() {
  [ -n "$ping_url" ] || return 0
  curl -fsS -m 10 --retry 3 -o /dev/null "$ping_url$1" || log "ping failed"
}

if ! command -v age >/dev/null || ! command -v rclone >/dev/null; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends age rclone >/dev/null
fi

work=$(mktemp -d /root/offsite-backup.XXXXXX)
trap 'rc=$?; rm -rf "$work"; [ "$rc" = 0 ] || ping /fail' EXIT
chmod 700 "$work"
printf '%s\n' "$recipient" >"$work/recipients"

# rclone writes refreshed OAuth tokens back to its config; a throwaway copy is fine because
# the refresh token in OpenBao stays valid.
(umask 077; openbao_field runner/backup rclone_conf >"$work/rclone.conf")
[ -s "$work/rclone.conf" ] || { log "rclone_conf is empty"; exit 1; }
export RCLONE_CONFIG="$work/rclone.conf"

stage="$work/homelab-backup"
mkdir -p "$stage/runner" "$stage/proxmox" "$stage/openbao"

# Runner
tar -C / -cf "$stage/runner/etc-homelab.tar" etc/homelab
tar -C / -cf "$stage/runner/ssh.tar" root/.ssh/id_ed25519_homelab root/.ssh/id_ed25519_homelab.pub
find terraform -name terraform.tfstate -not -path '*/.terraform/*' -print0 |
  tar --null -T - -cf "$stage/runner/tfstate.tar"

# Proxmox host: PBS encryption keys (none until PBS client-side encryption is on).
ssh "${HOST_SSH[@]}" "root@$PVE_HOST" \
  'cd /etc/pve/priv/storage 2>/dev/null && ls *.enc >/dev/null 2>&1 && tar -cf - *.enc || true' \
  >"$stage/proxmox/pbs-keys.tar"
[ -s "$stage/proxmox/pbs-keys.tar" ] || { rm -f "$stage/proxmox/pbs-keys.tar"; log "no PBS encryption key on the host (yet)"; }

# OpenBao data. The file backend writes each entry as its own file, so a copy taken while it
# runs restores to a usable (at worst slightly older) state.
ssh "${CT_SSH[@]}" "root@$OPENBAO_IP" 'tar -C /var/lib/openbao -cf - data' \
  >"$stage/openbao/data.tar"

{
  echo "created=$(date -Is)"
  echo "commit=$(git rev-parse HEAD 2>/dev/null || echo unknown)"
  echo "restore: see README.md, 'Off-site backup'"
} >"$stage/MANIFEST"

name="homelab-$(date -u +%Y%m%dT%H%M%SZ).tar.zst.age"
tar -C "$work" -cf - homelab-backup | zstd -q -19 -T0 | age -R "$work/recipients" >"$work/$name"
rm -rf "$stage"

rclone copyto --retries 5 "$work/$name" "$remote/$name"
remote_size=$(rclone lsjson --files-only --include "$name" "$remote" | jq -r '.[0].Size')
local_size=$(stat -c %s "$work/$name")
if [ "$remote_size" != "$local_size" ]; then
  log "uploaded size $remote_size differs from $local_size"; exit 1
fi
log "uploaded $name ($local_size bytes) to $remote"

rclone delete --min-age "${keep_days:-90}d" --include 'homelab-*.tar.zst.age' "$remote" \
  || log "pruning archives older than ${keep_days:-90} days failed"
ping ""
