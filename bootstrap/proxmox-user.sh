#!/usr/bin/env bash
# Run ON THE PROXMOX HOST. Gives the runner its own Proxmox account (gitops@pve) with only the
# privileges OpenTofu needs, and writes its API token into the runner's env file. It cannot
# manage users or permissions, power off the node or read other guests' backups. Idempotent.
set -euo pipefail
CTID="${CTID:-110}"
USER_ID=gitops@pve
TOKEN_ID=runner
ROLE=HomelabGitOps
PRIVS="Datastore.Allocate Datastore.AllocateSpace Datastore.AllocateTemplate Datastore.Audit
SDN.Use Sys.AccessNetwork Sys.Audit Sys.Modify
VM.Allocate VM.Audit VM.Clone VM.Config.CDROM VM.Config.CPU VM.Config.Cloudinit VM.Config.Disk
VM.Config.HWType VM.Config.Memory VM.Config.Network VM.Config.Options VM.PowerMgmt
VM.GuestAgent.Audit"
privs=$(echo $PRIVS | tr ' ' ',')

if pveum role list --output-format json | jq -e --arg r "$ROLE" '.[]|select(.roleid==$r)' >/dev/null; then
  pveum role modify "$ROLE" --privs "$privs"
else
  pveum role add "$ROLE" --privs "$privs"
fi
pveum user list --output-format json | jq -e --arg u "$USER_ID" '.[]|select(.userid==$u)' >/dev/null \
  || pveum user add "$USER_ID" --comment "GitOps runner (homelab repo)"
pveum acl modify / --users "$USER_ID" --roles "$ROLE"

# The token secret is shown once: it goes straight into the runner's env file, never printed.
if ! pct exec "$CTID" -- grep -q "^TF_VAR_proxmox_api_token=$USER_ID!" /etc/homelab/env 2>/dev/null; then
  if pveum user token list "$USER_ID" --output-format json | jq -e --arg t "$TOKEN_ID" '.[]|select(.tokenid==$t)' >/dev/null; then
    pveum user token remove "$USER_ID" "$TOKEN_ID" >/dev/null
  fi
  # Keep the previous env file, to roll back if a privilege turns out to be missing.
  pct exec "$CTID" -- sh -c 'test ! -s /etc/homelab/env || cp -p /etc/homelab/env /etc/homelab/env.before-gitops-user'
  secret=$(pveum user token add "$USER_ID" "$TOKEN_ID" --privsep 0 --output-format json | jq -r .value)
  printf 'TF_VAR_proxmox_api_token=%s!%s=%s\n' "$USER_ID" "$TOKEN_ID" "$secret" | pct exec "$CTID" -- sh -c '
    umask 077; read -r line
    { grep -v "^TF_VAR_proxmox_api_token=" /etc/homelab/env 2>/dev/null; printf "%s\n" "$line"; } > /etc/homelab/env.new
    mv /etc/homelab/env.new /etc/homelab/env'
  unset secret
  echo "runner now uses $USER_ID!$TOKEN_ID"
fi

# The runner's SSH key is accepted only from the runner's address.
ip=$(pct config "$CTID" | sed -nE 's/^net0:.*[,:]?ip=([0-9.]+).*/\1/p' | head -1)
pub=$(pct exec "$CTID" -- cat /root/.ssh/id_ed25519_homelab.pub)
blob=$(awk '{print $2}' <<<"$pub")
keys=$(readlink -f /root/.ssh/authorized_keys)
if [ -n "$ip" ] && ! grep -F "$blob" "$keys" | grep -q '^from='; then
  cp "$keys" /root/authorized_keys.before-gitops-user
  new=$(grep -vF "$blob" "$keys" || true)
  printf '%s\nfrom="%s",no-agent-forwarding,no-X11-forwarding %s\n' "$new" "$ip" "$pub" > "$keys"
  echo "runner SSH key limited to $ip"
fi
