# Sourced on the runner. OpenBao sits on a private bridge inside the Proxmox host, so SSH to
# its LXC jumps through the host, and everyone else uses the host's port 8200.
PVE_HOST="${TF_VAR_proxmox_url#*://}"
PVE_HOST="${PVE_HOST%%[:/]*}"
OPENBAO_IP="${HOMELAB_OPENBAO_IP:-10.10.10.2}"
OPENBAO_KEY=/root/.ssh/id_ed25519_homelab
HOST_SSH=(-i "$OPENBAO_KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -o BatchMode=yes)
CT_SSH=("${HOST_SSH[@]}" -o "ProxyCommand=ssh -i $OPENBAO_KEY -o StrictHostKeyChecking=accept-new -o BatchMode=yes -W %h:%p root@$PVE_HOST")

APPROLE_FILE=/etc/homelab/openbao-approle.json

# Run a command in the OpenBao LXC, logged in as the runner's narrow AppRole (read
# secret/runner/*, set the Kubernetes auth config). The secret id travels on stdin.
openbao_as_runner() {
  jq -r '.role_id, .secret_id' "$APPROLE_FILE" | ssh "${CT_SSH[@]}" "root@$OPENBAO_IP" "
    set -e
    export BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/etc/openbao/tls/ca.crt
    read -r role; read -r secret
    BAO_TOKEN=\$(printf %s \"\$secret\" | bao write -field=token auth/approle/login role_id=\"\$role\" secret_id=-)
    export BAO_TOKEN
    $1"
}
