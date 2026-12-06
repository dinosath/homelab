#!/usr/bin/env bash
# One-time OpenBao initialisation + setup, run by reconcile.sh on the GitOps runner.
#
#   - `bao operator init` (auto-unseal: it yields recovery keys and a root token). The JSON goes
#     straight into $INIT_FILE (mode 600); nothing secret is printed or logged.
#   - then k/v v2 at secret/, Kubernetes auth, and the External Secrets policy and role
#     (what `mise run vault-setup` does by hand). The root token reaches the pod on stdin,
#     never in an argument list.
# Does nothing when OpenBao is already initialised and the setup marker exists.
# Copy $INIT_FILE to a password manager, then consider revoking the root token.
set -euo pipefail

INIT_FILE="${HOMELAB_OPENBAO_INIT_FILE:-/etc/homelab/openbao-init.json}"
DONE_FILE="${HOMELAB_OPENBAO_SETUP_DONE:-/etc/homelab/openbao-setup.done}"
log() { printf '%s openbao-init: %s\n' "$(date -Is)" "$*"; }
bao() { kubectl -n openbao exec -i openbao-0 -- env VAULT_ADDR=http://127.0.0.1:8200 bao "$@" </dev/null; }

[ -e "$DONE_FILE" ] && exit 0

phase=$(kubectl -n openbao get pod openbao-0 -o jsonpath='{.status.phase}' 2>/dev/null || true)
[ "$phase" = Running ] || { log "openbao-0 not running yet (phase=${phase:-none}); later"; exit 0; }

# `bao status` exits 2 when sealed/uninitialised; only the fields matter.
status=$(bao status -format=json 2>/dev/null || true)
initialized=$(jq -r '.initialized' <<<"$status" 2>/dev/null || echo unknown)
case "$initialized" in
  false)
    if [ -e "$INIT_FILE" ]; then
      log "$INIT_FILE exists but OpenBao is not initialised: refusing to overwrite it"; exit 1
    fi
    (umask 077; bao operator init -format=json -recovery-shares=3 -recovery-threshold=2 > "$INIT_FILE")
    log "initialised; recovery keys and root token written to $INIT_FILE (mode 600)"
    ;;
  true) [ -e "$INIT_FILE" ] || { log "initialised, but $INIT_FILE is missing: finish setup by hand"; exit 1; } ;;
  *) log "cannot read status yet; later"; exit 0 ;;
esac

# Wait for auto-unseal.
for _ in $(seq 1 30); do
  [ "$(bao status -format=json 2>/dev/null | jq -r '.sealed' 2>/dev/null || true)" = false ] && break
  sleep 2
done

jq -r '.root_token' "$INIT_FILE" | kubectl -n openbao exec -i openbao-0 -- sh -c '
  read -r VAULT_TOKEN; export VAULT_TOKEN VAULT_ADDR=http://127.0.0.1:8200
  bao secrets list | grep -q "^secret/" || bao secrets enable -path=secret kv-v2
  bao auth list | grep -q "^kubernetes/" || bao auth enable kubernetes
  bao write auth/kubernetes/config \
    kubernetes_host=https://kubernetes.default.svc:443 \
    kubernetes_ca_cert=@/var/run/secrets/kubernetes.io/serviceaccount/ca.crt
  printf "path \"secret/data/*\" {\n  capabilities = [\"read\"]\n}\n" | bao policy write external-secrets -
  bao write auth/kubernetes/role/external-secrets \
    bound_service_account_names=external-secrets \
    bound_service_account_namespaces=external-secrets \
    policies=external-secrets ttl=24h
' >/dev/null
touch "$DONE_FILE"
log "setup done: secret/ (kv v2), Kubernetes auth, external-secrets policy and role"
