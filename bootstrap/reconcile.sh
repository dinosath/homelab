#!/usr/bin/env bash
# GitOps reconcile loop for Proxmox + Talos. Run by homelab-reconcile.timer on the
# runner LXC (via `mise run reconcile`), or by hand.
#
#   1. fast-forward the checkout to origin/$HOMELAB_BRANCH
#   2. tofu plan; apply it unless it would destroy/replace something
#      (touch /etc/homelab/allow-destroy to allow ONE such apply; the flag is consumed)
#   3. refresh kubeconfig/talosconfig; create OpenBao's seal key + Secret; bootstrap ArgoCD if the cluster has none yet
#
# ArgoCD then reconciles everything inside the cluster from the same repo.
set -euo pipefail
# Everything runs inside main(): bash parses a whole function before executing it, so
# the `git merge` below can replace this very file without confusing the running shell
# (a plain top-level script is read incrementally and would resume at stale offsets).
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
  fi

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

  # OpenBao's auto-unseal key (static seal). Generated once on the runner, never printed,
  # never in Git, and never overwritten: replacing it would make every secret in OpenBao
  # unreadable, so keep an offline copy. The Secret is re-applied from the file each run.
  SEAL_KEY="${HOMELAB_SEAL_KEY_FILE:-/etc/homelab/openbao-seal.key}"
  if [ ! -e "$SEAL_KEY" ]; then
    (umask 077; openssl rand -out "$SEAL_KEY" 32)
    log "created $SEAL_KEY (keep an offline copy; it cannot be recovered)"
  fi
  [ "$(stat -c %s "$SEAL_KEY")" = 32 ] || { log "$SEAL_KEY must be exactly 32 bytes"; exit 1; }
  kubectl create namespace openbao --dry-run=client -o yaml | kubectl apply -f - >/dev/null 2>&1
  kubectl -n openbao create secret generic openbao-seal-key --from-file=key="$SEAL_KEY" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  # Initialise OpenBao once (output goes to a root-only file, never printed).
  if kubectl get namespace argocd >/dev/null 2>&1; then
    bootstrap/openbao-init.sh || log "openbao-init failed (see above); will retry next run"
  fi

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
