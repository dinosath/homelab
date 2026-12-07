# Sourced on the runner. OpenBao sits on a private bridge inside the Proxmox host, so SSH to
# its LXC jumps through the host, and everyone else uses the host's port 8200.
PVE_HOST="${TF_VAR_proxmox_url#*://}"
PVE_HOST="${PVE_HOST%%[:/]*}"
OPENBAO_IP="${HOMELAB_OPENBAO_IP:-10.10.10.2}"
OPENBAO_KEY=/root/.ssh/id_ed25519_homelab
HOST_SSH=(-i "$OPENBAO_KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -o BatchMode=yes)
CT_SSH=("${HOST_SSH[@]}" -o "ProxyCommand=ssh -i $OPENBAO_KEY -o StrictHostKeyChecking=accept-new -o BatchMode=yes -W %h:%p root@$PVE_HOST")
