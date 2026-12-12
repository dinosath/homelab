#!/usr/bin/env bash
# GitOps reconcile loop for Proxmox + Talos. Run by homelab-reconcile.timer on the
# runner LXC (via `mise run reconcile`), or by hand.
#
#   1. fast-forward the checkout to origin/$HOMELAB_BRANCH
#   2. tofu plan; apply it unless it would destroy/replace something
#      (touch /etc/homelab/allow-destroy to allow ONE such apply; the flag is consumed)
#   3. refresh kubeconfig/talosconfig; apply and configure the OpenBao LXC; bootstrap ArgoCD if the cluster has none yet
#
# ArgoCD then reconciles everything inside the cluster from the same repo.
set -euo pipefail
# Everything runs inside main(): bash parses a whole function before executing it, so
# the `git merge` below can replace this very file without confusing the running shell
# (a plain top-level script is read incrementally and would resume at stale offsets).
# A field of a runner-only secret in OpenBao; empty if absent. External Secrets is denied
# secret/runner/*. The root token travels on stdin, never in an argument list.
openbao_field() {
  local init=/etc/homelab/openbao-init.json
  [ -r "$init" ] || return 0
  jq -r .root_token "$init" | ssh "${CT_SSH[@]}" "root@$OPENBAO_IP" \
    "read -r BAO_TOKEN; export BAO_TOKEN BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/etc/openbao/tls/ca.crt
     bao kv get -mount=secret -field=$2 $1" 2>/dev/null || true
}

netbird_apply() {
  local rc=0
  tofu -chdir=terraform/netbird init -input=false >/dev/null || return 1
  tofu -chdir=terraform/netbird plan -input=false -detailed-exitcode -out=tfplan >terraform/netbird/plan.log 2>&1 || rc=$?
  case "$rc" in
    0) ;;
    2) if tofu -chdir=terraform/netbird show -json tfplan | grep -Eq '"actions":\[[^]]*"delete"'; then
         log "REFUSING: the NetBird plan deletes or replaces something; see terraform/netbird/plan.log"
         return 1
       fi
       tofu -chdir=terraform/netbird apply -input=false tfplan || return 1 ;;
    *) cat terraform/netbird/plan.log; return 1 ;;
  esac
  rm -f terraform/netbird/tfplan
}

main() {
  cd "$(dirname "$0")/.."

  BRANCH="${HOMELAB_BRANCH:-main}"
  ALLOW_DESTROY_FLAG="${HOMELAB_ALLOW_DESTROY_FLAG:-/etc/homelab/allow-destroy}"
  log() { printf '%s reconcile: %s\n' "$(date -Is)" "$*"; }

  exec 9>/run/lock/homelab-reconcile.lock
  flock -n 9 || { log "another run is in progress"; exit 0; }

  if [ -d .git ] && [ -z "${HOMELAB_NO_PULL:-}" ]; then
    git fetch --quiet origin "$BRANCH"
    git checkout --quiet "$BRANCH" 2>/dev/null || git checkout --quiet -B "$BRANCH" "origin/$BRANCH"
    git merge --ff-only --quiet "origin/$BRANCH" || { log "checkout can't fast-forward to origin/$BRANCH"; exit 1; }
    log "at $(git rev-parse --short HEAD)"
    # main() was parsed from the old file: start over so a new commit is applied in full.
    HOMELAB_NO_PULL=1 exec bootstrap/reconcile.sh
  fi

  # The runner's own setup (packages, systemd units, timers): ansible/playbooks/runner.yml.
  # Older runners' units hid Ansible from mise; the playbooks need it.
  unset MISE_DISABLE_TOOLS
  mise run runner-setup || log "runner setup failed (mise run runner-setup); continuing"

  cd terraform
  tofu init -input=false >/dev/null
  trap 'rm -f tfplan' EXIT
  rc=0
  tofu plan -input=false -detailed-exitcode -out=tfplan >plan.log 2>&1 || rc=$?
  case "$rc" in
    0) log "infrastructure matches Git" ;;
    2)
      if tofu show -json tfplan | grep -Eq '"actions":\[[^]]*"delete"'; then
        if [ -e "$ALLOW_DESTROY_FLAG" ]; then
          log "plan destroys/replaces resources and $ALLOW_DESTROY_FLAG exists: applying once"
          rm -f "$ALLOW_DESTROY_FLAG"
        else
          log "REFUSING: plan destroys or replaces resources. Review terraform/plan.log, then"
          log "  touch $ALLOW_DESTROY_FLAG   (consumed by the next run)"
          exit 2
        fi
      fi
      tofu apply -input=false tfplan
      ;;
    *) cat plan.log; log "tofu plan failed"; exit 1 ;;
  esac
  cd ..

  mise run kubeconfig >/dev/null

  # OpenBao lives in its own LXC with its own OpenTofu state (never destroyed with the cluster).
  tofu -chdir=terraform/openbao init -input=false >/dev/null
  rc=0
  tofu -chdir=terraform/openbao plan -input=false -detailed-exitcode -out=tfplan >terraform/openbao/plan.log 2>&1 || rc=$?
  case "$rc" in
    0) ;;
    2) if tofu -chdir=terraform/openbao show -json tfplan | grep -Eq '"actions":\[[^]]*"delete"'; then
         log "REFUSING: the OpenBao plan destroys or replaces its LXC; see terraform/openbao/plan.log"
         exit 2
       fi
       tofu -chdir=terraform/openbao apply -input=false tfplan ;;
    *) cat terraform/openbao/plan.log; log "OpenBao tofu plan failed"; exit 1 ;;
  esac
  rm -f terraform/openbao/tfplan
  . bootstrap/lib-openbao.sh
  ssh "${HOST_SSH[@]}" "root@$PVE_HOST" bash -s -- "$OPENBAO_IP" <bootstrap/host-network.sh \
    || log "host network setup failed (see above); will retry next run"
  bootstrap/openbao.sh || log "openbao setup failed (see above); will retry next run"

  # NetBird access to OpenBao (terraform/netbird). The only input is a NetBird API token,
  # stored in OpenBao as secret/runner/netbird, key `token` (enter it in the OpenBao UI).
  nb_token="${TF_VAR_netbird_token:-$(openbao_field runner/netbird token)}"
  if [ -n "$nb_token" ] && [ -z "${TF_VAR_base_domain:-}" ]; then
    log "NetBird token present but TF_VAR_base_domain is not set in .env: skipping NetBird"
  elif [ -n "$nb_token" ]; then
    (export TF_VAR_netbird_token="$nb_token"; netbird_apply) || log "NetBird apply failed (see above); will retry next run"
  fi
  unset nb_token

  # Sign in with Google for OpenBao and Proxmox, once secret/runner/google-oidc exists.
  mise run google-login || log "Google login setup failed (mise run google-login); will retry next run"

  if ! kubectl get namespace argocd >/dev/null 2>&1; then
    # The Applications in kubernetes/apps track `main`; bootstrapping from another
    # branch would deploy a different tree than the one just applied.
    if [ "$BRANCH" = main ]; then
      log "no ArgoCD yet: bootstrapping"
      mise run gitops
    else
      log "no ArgoCD yet, but branch is $BRANCH (apps track main): skipping bootstrap"
    fi
  fi
  log "done"
}

main "$@"
exit $?
