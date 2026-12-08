#!/usr/bin/env bash
# Run ON THE PROXMOX HOST. Proves the newest OpenBao backup can be restored: restores it to a
# throwaway CT with no network, checks it starts and unseals, then destroys that CT.
set -euo pipefail
SOURCE="${SOURCE:-111}"
TEST_ID="${TEST_ID:-911}"
STORAGE="${STORAGE:-local-lvm}"
DUMP_DIR="${DUMP_DIR:-/var/lib/vz/dump}"
export LC_ALL=C

if pct status "$TEST_ID" >/dev/null 2>&1; then echo "CT $TEST_ID already exists; set TEST_ID" >&2; exit 1; fi
archive=$(ls -1t "$DUMP_DIR"/vzdump-lxc-"$SOURCE"-*.tar.zst 2>/dev/null | head -1)
[ -n "$archive" ] || { echo "no backup of CT $SOURCE in $DUMP_DIR" >&2; exit 1; }
echo "restoring $archive to CT $TEST_ID"
trap 'pct stop "$TEST_ID" >/dev/null 2>&1 || true; pct destroy "$TEST_ID" >/dev/null 2>&1 || true' EXIT
pct restore "$TEST_ID" "$archive" --storage "$STORAGE" >/dev/null
pct set "$TEST_ID" --delete net0 --onboot 0
pct start "$TEST_ID"
for _ in $(seq 1 30); do
  status=$(pct exec "$TEST_ID" -- env BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/etc/openbao/tls/ca.crt \
    bao status -format=json 2>/dev/null || true)
  if jq -e '.initialized == true and .sealed == false' >/dev/null 2>&1 <<<"$status"; then
    echo "OK: restored OpenBao is initialised and unsealed"; exit 0
  fi
  sleep 2
done
echo "FAILED: restored OpenBao did not come up unsealed" >&2
exit 1
