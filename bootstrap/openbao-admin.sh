#!/usr/bin/env bash
# Run on the runner, by a person: creates or resets the OpenBao UI login "admin" (method
# "Username"), so the root token isn't needed day to day. The password is never stored.
set -euo pipefail
cd "$(dirname "$0")/.."
. bootstrap/lib-openbao.sh
INIT_FILE=/etc/homelab/openbao-init.json
if [ -r "$INIT_FILE" ]; then token=$(jq -r .root_token "$INIT_FILE")
else read -rsp "OpenBao root token: " token; echo; fi
read -rsp "New password for admin (12+ characters): " pw; echo
read -rsp "Again: " pw2; echo
[ "$pw" = "$pw2" ] || { echo "passwords differ" >&2; exit 1; }
[ "${#pw}" -ge 12 ] || { echo "too short" >&2; exit 1; }
# Token and password travel on stdin, never in an argument list.
printf '%s\n%s' "$token" "$pw" | ssh "${CT_SSH[@]}" "root@$OPENBAO_IP" '
  read -r BAO_TOKEN
  export BAO_TOKEN BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/etc/openbao/tls/ca.crt
  bao write auth/userpass/users/admin password=- token_policies=admin token_ttl=1h token_max_ttl=12h'
