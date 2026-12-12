#!/usr/bin/env bash
# "Sign in with Google" for OpenBao and Proxmox, straight against Google (no IdP of our own).
# Run by reconcile.sh on the GitOps runner after OpenBao and NetBird; idempotent, and does
# nothing until the settings exist. Never prints a secret.
#
# Settings: OpenBao secret `secret/runner/google-oidc` (External Secrets can't read it):
#   client_id      the Google OAuth client ID (...apps.googleusercontent.com)
#   client_secret  its secret
#   admin_emails   Google accounts that get full admin, comma- or space-separated
#
# What it sets up:
#   OpenBao: auth method `oidc` (role `google`, policy `homelab-admin`: everything), allowed
#            only for admin_emails. Google accepts only redirect URIs on a public domain, so
#            this works at https://vault.<node>.nb.<base_domain> (NetBird), not at the LAN IP.
#   Proxmox: OpenID realm `google` (username = e-mail), one user <email>@google per admin
#            with the Administrator role on /. Works at the Proxmox NetBird URL.
# The Google client must list both redirect URIs (README, "Sign in with Google").
set -euo pipefail
cd "$(dirname "$0")/.."
log() { printf '%s google-login: %s\n' "$(date -Is)" "$*"; }
. bootstrap/lib-openbao.sh

INIT_FILE=/etc/homelab/openbao-init.json
MARKER=/etc/homelab/google-login.sha256
# Bump when what this script configures changes, so it is applied again.
CONFIG_VERSION=1

client_id=$(openbao_field runner/google-oidc client_id)
client_secret=$(openbao_field runner/google-oidc client_secret)
emails=$(openbao_field runner/google-oidc admin_emails | tr ',' ' ' | xargs -n1 2>/dev/null | sort -u | xargs || true)
if [ -z "$client_id" ] || [ -z "$client_secret" ] || [ -z "$emails" ]; then
  exit 0   # not set up (yet)
fi

# Strict formats: these values reach remote shells and command lines.
[[ "$client_id" =~ ^[0-9A-Za-z-]+\.apps\.googleusercontent\.com$ ]] || { log "client_id is not a Google OAuth client ID"; exit 1; }
[[ "$client_secret" =~ ^[0-9A-Za-z_-]+$ ]] || { log "client_secret has unexpected characters"; exit 1; }
for e in $emails; do
  [[ "$e" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]+$ ]] || { log "admin_emails: '$e' is not an e-mail address"; exit 1; }
done
[ -r "$INIT_FILE" ] || { log "no $INIT_FILE (root token): skipping"; exit 0; }
[ -n "${TF_VAR_base_domain:-}" ] || { log "TF_VAR_base_domain is not set in .env: skipping"; exit 0; }
vault_domain="${TF_VAR_vault_domain:-vault.${TF_VAR_proxmox_node}.nb.${TF_VAR_base_domain}}"

want=$(printf '%s\n' "$CONFIG_VERSION" "$client_id" "$client_secret" "$emails" "$vault_domain" | sha256sum | cut -d' ' -f1)
[ "$(cat "$MARKER" 2>/dev/null)" = "$want" ] && exit 0

# ── OpenBao ──
# shellcheck disable=SC2086 # one address per word
email_json=$(printf '%s\n' $emails | jq -Rn '[inputs]')
oidc_config=$(jq -n --arg id "$client_id" --arg secret "$client_secret" \
  '{oidc_discovery_url: "https://accounts.google.com", oidc_client_id: $id, oidc_client_secret: $secret, default_role: "google"}')
role=$(jq -n --argjson emails "$email_json" --arg ui "https://$vault_domain/ui/vault/auth/oidc/oidc/callback" '{
  role_type: "oidc", user_claim: "email", oidc_scopes: ["openid", "email"],
  bound_claims: {email: $emails},
  allowed_redirect_uris: [$ui, "http://localhost:8250/oidc/callback"],
  token_policies: ["homelab-admin"], token_ttl: "8h", token_max_ttl: "24h"}')
# Line 1: root token. Line 2: OIDC config. Line 3: role. All on stdin, never in argv.
{ jq -r .root_token "$INIT_FILE"; jq -c . <<<"$oidc_config"; jq -c . <<<"$role"; } |
  ssh "${CT_SSH[@]}" "root@$OPENBAO_IP" '
  set -e
  read -r BAO_TOKEN; read -r config; read -r role
  export BAO_TOKEN BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/etc/openbao/tls/ca.crt
  bao auth list | grep -q "^oidc/" || bao auth enable oidc
  printf "path \"*\" {\n  capabilities = [\"create\", \"read\", \"update\", \"patch\", \"delete\", \"list\", \"sudo\"]\n}\n" \
    | bao policy write homelab-admin -
  printf "%s" "$config" | bao write auth/oidc/config -
  printf "%s" "$role"   | bao write auth/oidc/role/google -
' >/dev/null
log "OpenBao: Google login for $(wc -w <<<"$emails") account(s) at https://$vault_domain"

# ── Proxmox ──
# pveum takes the client key only as an argument; it is visible to root on the host for the
# instant the command runs, never on the runner or in a log.
{ printf '%s\n' "$client_id" "$client_secret" "$emails"; } |
  ssh "${HOST_SSH[@]}" "root@$PVE_HOST" '
  set -e
  read -r id; read -r key; read -r emails
  if pveum realm list --output-format json | grep -q "\"realm\":\"google\""; then
    pveum realm modify google --client-id "$id" --client-key "$key" >/dev/null
  else
    pveum realm add google --type openid --issuer-url https://accounts.google.com \
      --client-id "$id" --client-key "$key" --username-claim email --scopes "openid email" \
      --autocreate 0 --comment "Sign in with Google (bootstrap/google-login.sh)" >/dev/null
  fi
  for e in $emails; do
    pveum user list --output-format json | grep -q "\"userid\":\"$e@google\"" \
      || pveum user add "$e@google" --comment "Google login" >/dev/null
    pveum acl modify / --users "$e@google" --roles Administrator
  done
'
log "Proxmox: realm google, Administrator for $(wc -w <<<"$emails") account(s)"

echo "$want" > "$MARKER"
