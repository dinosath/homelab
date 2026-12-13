#!/usr/bin/env bash
# Installs and configures OpenBao in its LXC (terraform/openbao). Run by ansible/playbooks/reconcile.yml on the
# GitOps runner; idempotent. Nothing secret is ever printed.
#
#   - TLS: a private CA on the runner signs the server certificate (renewed 30 days early).
#     The CA goes to the cluster as ConfigMap external-secrets/openbao-ca.
#   - Auto-unseal: static key /etc/homelab/openbao-seal.key (runner), copied into the LXC.
#     It is never generated when the LXC already holds data: a new key could not open it.
#   - First run only: `bao operator init` into /etc/homelab/openbao-init.json (mode 600).
#   - Kubernetes auth + External Secrets policy/role, redone whenever the cluster CA changes
#     (a rebuilt cluster). Needs the root token from the init file.
set -euo pipefail

VERSION=2.5.5
DEB_SHA256=b86386c8c48a442d51979b754d1f3495c607a528dcbf9f697eb2819d5ac7aa3d
# shellcheck source=bootstrap/lib-openbao.sh
. "$(dirname "$0")/lib-openbao.sh"
IP="$OPENBAO_IP"
K8S_API="${HOMELAB_K8S_API:-https://192.168.1.171:6443}"
STATE_DIR=/etc/homelab
SEAL_KEY="$STATE_DIR/openbao-seal.key"
INIT_FILE="$STATE_DIR/openbao-init.json"
AUTH_MARKER="$STATE_DIR/openbao-k8s-auth.sha256"
TLS="$STATE_DIR/openbao-tls"

log() { printf '%s openbao: %s\n' "$(date -Is)" "$*"; }
ct() { ssh "${CT_SSH[@]}" "root@$IP" "$@"; }
cbao() { ct "BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/etc/openbao/tls/ca.crt bao $*" </dev/null; }

for _ in $(seq 1 30); do ct true </dev/null 2>/dev/null && break; sleep 4; done
ct true </dev/null || { log "no SSH to $IP"; exit 1; }

# ── Package ──
installed=$(ct "dpkg-query -W -f='\${Version}' openbao 2>/dev/null || true" </dev/null)
if [[ "$installed" != "$VERSION"* ]]; then
  log "installing openbao $VERSION"
  ct "set -e; export DEBIAN_FRONTEND=noninteractive LC_ALL=C
      apt-get update -qq && apt-get install -y -qq curl ca-certificates openssl >/dev/null
      curl -fsSL -o /root/openbao.deb https://github.com/openbao/openbao/releases/download/v$VERSION/openbao_${VERSION}_linux_amd64.deb
      echo '$DEB_SHA256  /root/openbao.deb' | sha256sum -c --quiet -
      apt-get install -y -qq /root/openbao.deb >/dev/null && rm /root/openbao.deb" </dev/null
fi

# ── TLS (on the runner) ──
mkdir -p "$TLS"; chmod 700 "$TLS"
if [ ! -f "$TLS/ca.key" ]; then
  (umask 077; openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
    -keyout "$TLS/ca.key" -out "$TLS/ca.crt" -subj "/CN=homelab OpenBao CA" 2>/dev/null)
fi
covers() { openssl x509 -noout -checkip "$1" -in "$TLS/server.crt" | grep -q 'does match'; }
if [ ! -f "$TLS/server.crt" ] || ! openssl x509 -checkend 2592000 -noout -in "$TLS/server.crt" >/dev/null \
   || ! covers "$IP" || ! covers "$PVE_HOST"; then
  log "issuing server certificate for $PVE_HOST and $IP"
  (umask 077
   openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$TLS/server.key" \
     -out "$TLS/server.csr" -subj "/CN=openbao" 2>/dev/null
   printf 'subjectAltName=IP:%s,IP:%s,IP:127.0.0.1,DNS:openbao.homelab.local\nextendedKeyUsage=serverAuth\n' "$PVE_HOST" "$IP" > "$TLS/ext"
   openssl x509 -req -in "$TLS/server.csr" -CA "$TLS/ca.crt" -CAkey "$TLS/ca.key" -CAcreateserial \
     -days 825 -extfile "$TLS/ext" -out "$TLS/server.crt" 2>/dev/null)
fi

# ── Seal key ──
has_data=$(ct "[ -d /var/lib/openbao/data/core ] && echo yes || echo no" </dev/null)
if [ ! -e "$SEAL_KEY" ]; then
  [ "$has_data" = no ] || { log "the LXC holds data but $SEAL_KEY is missing: restore the key (README)"; exit 1; }
  (umask 077; openssl rand -out "$SEAL_KEY" 32)
  log "created $SEAL_KEY (keep an offline copy; it cannot be recovered)"
fi
[ "$(stat -c %s "$SEAL_KEY")" = 32 ] || { log "$SEAL_KEY must be exactly 32 bytes"; exit 1; }
remote_key=$(ct "sha256sum /etc/openbao/seal.key 2>/dev/null | cut -d' ' -f1" </dev/null)
if [ -n "$remote_key" ] && [ "$has_data" = yes ] && [ "$remote_key" != "$(sha256sum "$SEAL_KEY" | cut -d' ' -f1)" ]; then
  log "seal key on the runner differs from the one in the LXC: refusing to replace it"; exit 1
fi

# ── Config and files; restart only on change ──
config=$(cat <<HCL
# Managed by bootstrap/openbao.sh
ui       = true
api_addr = "https://$PVE_HOST:8200"

listener "tcp" {
  address       = "0.0.0.0:8200"
  tls_cert_file = "/etc/openbao/tls/server.crt"
  tls_key_file  = "/etc/openbao/tls/server.key"
}

storage "file" {
  path = "/var/lib/openbao/data"
}

seal "static" {
  current_key_id = "homelab-1"
  current_key    = "file:///etc/openbao/seal.key"
}
HCL
)
changed=0
put() { # put <local file> <remote path> <mode>
  local want have
  want=$(sha256sum "$1" | cut -d' ' -f1)
  have=$(ct "sha256sum $2 2>/dev/null | cut -d' ' -f1" </dev/null)
  [ "$want" = "$have" ] && return 0
  ct "umask 077; cat > $2.new && chown openbao:openbao $2.new && chmod $3 $2.new && mv $2.new $2" < "$1"
  changed=1
}
ct "install -d -o openbao -g openbao -m 750 /etc/openbao /etc/openbao/tls /var/lib/openbao /var/lib/openbao/data" </dev/null
printf '%s\n' "$config" > "$TLS/openbao.hcl"
put "$TLS/openbao.hcl" /etc/openbao/openbao.hcl 640
put "$TLS/ca.crt"      /etc/openbao/tls/ca.crt 644
put "$TLS/server.crt"  /etc/openbao/tls/server.crt 644
put "$TLS/server.key"  /etc/openbao/tls/server.key 400
put "$SEAL_KEY"        /etc/openbao/seal.key 400
ct "systemctl enable -q openbao" </dev/null
if [ "$changed" = 1 ]; then log "configuration changed: restarting"; ct "systemctl restart openbao" </dev/null
else ct "systemctl is-active -q openbao || systemctl start openbao" </dev/null; fi

[ -z "${HOMELAB_OPENBAO_SKIP_INIT:-}" ] || { log "installed; init and setup skipped"; exit 0; }

# ── Init (once) ──
status=""
for _ in $(seq 1 30); do
  status=$(cbao "status -format=json" 2>/dev/null || true)
  [ -n "$status" ] && break; sleep 2
done
[ -n "$status" ] || { log "no answer from OpenBao (journalctl -u openbao on $IP)"; exit 1; }
if [ "$(jq -r .initialized <<<"$status")" = false ]; then
  [ ! -e "$INIT_FILE" ] || { log "$INIT_FILE exists but OpenBao is empty: move it aside first"; exit 1; }
  (umask 077; cbao "operator init -format=json -recovery-shares=3 -recovery-threshold=2" > "$INIT_FILE")
  rm -f "$AUTH_MARKER"
  log "initialised; recovery keys and root token written to $INIT_FILE (mode 600)"
  sleep 3
fi

# ── Cluster wiring ──
kubectl create namespace external-secrets --dry-run=client -o yaml | kubectl apply -f - >/dev/null 2>&1
kubectl -n external-secrets create configmap openbao-ca --from-file=ca.crt="$TLS/ca.crt" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

k8s_ca=$(kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
# Bump POLICY_VERSION when the policy below changes, so it is written again.
POLICY_VERSION=2
want=$(printf '%s %s %s' "$K8S_API" "$k8s_ca" "$POLICY_VERSION" | sha256sum | cut -d' ' -f1)
[ "$(cat "$AUTH_MARKER" 2>/dev/null)" = "$want" ] && exit 0
[ -e "$INIT_FILE" ] || { log "no $INIT_FILE: configure Kubernetes auth by hand"; exit 1; }

base64 -d <<<"$k8s_ca" | ct "cat > /etc/openbao/tls/kubernetes-ca.crt && chown openbao:openbao /etc/openbao/tls/kubernetes-ca.crt"
# The root token travels on stdin, never in an argument list.
jq -r .root_token "$INIT_FILE" | ct "
  set -e
  read -r BAO_TOKEN
  export BAO_TOKEN BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/etc/openbao/tls/ca.crt
  bao secrets list | grep -q '^secret/' || bao secrets enable -path=secret kv-v2
  bao auth list | grep -q '^kubernetes/' || bao auth enable kubernetes
  bao write auth/kubernetes/config kubernetes_host=$K8S_API \
    kubernetes_ca_cert=@/etc/openbao/tls/kubernetes-ca.crt disable_local_ca_jwt=true
  printf 'path \"secret/data/*\" {\n  capabilities = [\"read\"]\n}\npath \"secret/data/runner/*\" {\n  capabilities = [\"deny\"]\n}\n' | bao policy write external-secrets -
  bao write auth/kubernetes/role/external-secrets \
    bound_service_account_names=external-secrets \
    bound_service_account_namespaces=external-secrets \
    policies=external-secrets ttl=1h
" >/dev/null
echo "$want" > "$AUTH_MARKER"
log "Kubernetes auth, policy and role configured for $K8S_API"
