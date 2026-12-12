#!/usr/bin/env bash
# Runs as root on an agent VM, piped over SSH by bootstrap/reconcile.sh with the setup key
# prepended as NB_SETUP_KEY=... (never in an argument list). Installs the NetBird client
# from its apt repo and joins once; a peer that is already logged in is left alone.
#   $1  management URL; empty: NetBird cloud
set -euo pipefail

# All in main(), started with stdin from /dev/null: the script itself arrives on stdin, so
# nothing it runs (apt, netbird) may read from there.
main() {
  local mgmt="${1:-}"

  if ! command -v netbird >/dev/null; then
    install -d -m 755 /usr/share/keyrings
    curl -fsSL https://pkgs.netbird.io/debian/public.key -o /usr/share/keyrings/netbird.asc
    echo 'deb [signed-by=/usr/share/keyrings/netbird.asc] https://pkgs.netbird.io/debian stable main' \
      >/etc/apt/sources.list.d/netbird.list
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq netbird
  fi
  netbird service install >/dev/null 2>&1 || true
  netbird service start >/dev/null 2>&1 || true

  # Wait for the daemon socket.
  local i
  for i in $(seq 1 15); do netbird status >/dev/null 2>&1 && break; sleep 1; done

  if netbird status 2>&1 | grep -q NeedsLogin; then
    [ -n "${NB_SETUP_KEY:-}" ] || { echo "no setup key" >&2; exit 1; }
    export NB_SETUP_KEY
    if [ -n "$mgmt" ]; then export NB_MANAGEMENT_URL="$mgmt"; fi
    netbird up >/dev/null
    echo "joined NetBird as $(hostname)"
  elif ! netbird status 2>&1 | grep -q '^Management: Connected'; then
    netbird up >/dev/null || true
  fi
  unset NB_SETUP_KEY
}

main "$@" </dev/null
