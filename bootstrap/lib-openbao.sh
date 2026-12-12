# Sourced on the runner. OpenBao sits on a private bridge inside the Proxmox host, so SSH to
# its LXC jumps through the host, and everyone else uses the host's port 8200.
PVE_HOST="${TF_VAR_proxmox_url#*://}"
PVE_HOST="${PVE_HOST%%[:/]*}"
OPENBAO_IP="${HOMELAB_OPENBAO_IP:-10.10.10.2}"
OPENBAO_KEY=/root/.ssh/id_ed25519_homelab
HOST_SSH=(-i "$OPENBAO_KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -o BatchMode=yes)
CT_SSH=("${HOST_SSH[@]}" -o "ProxyCommand=ssh -i $OPENBAO_KEY -o StrictHostKeyChecking=accept-new -o BatchMode=yes -W %h:%p root@$PVE_HOST")

# openbao_field PATH KEY: a field of a runner-only secret in OpenBao; empty if absent. External Secrets is denied
# secret/runner/*. The root token travels on stdin, never in an argument list.
openbao_field() {
  local init=/etc/homelab/openbao-init.json
  [ -r "$init" ] || return 0
  jq -r .root_token "$init" | ssh "${CT_SSH[@]}" "root@$OPENBAO_IP" \
    "read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/etc/openbao/tls/ca.crt
     bao kv get -mount=secret -field=$2 $1" 2>/dev/null || true
}
