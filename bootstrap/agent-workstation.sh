#!/usr/bin/env bash
# Runs as root on an agent VM listed in agent_workstations (terraform/variables.tf), run
# by ansible/playbooks/reconcile.yml on every run. Idempotent and quick once installed:
#   - an XFCE desktop on VNC display :1 (TCP 5901) for user debian, reachable over the
#     NetBird interface (wt0) only: an nftables rule drops 5901 on every other interface
#   - Claude Code (native installer, keeps itself up to date) and the OpenAI Codex CLI (npm)
#   - every key in SSH_KEYS added to debian's authorized_keys (never removes one)
#   - optional sign-ins from OpenBao: CLAUDE_OAUTH_TOKEN (a `claude setup-token` token) and
#     CODEX_AUTH_JSON (a ~/.codex/auth.json made by `codex login` on another machine)
# reconcile.yml passes VNC_PASSWORD, SSH_KEYS, CLAUDE_OAUTH_TOKEN and CODEX_AUTH_JSON as env.
# The VNC password is also kept in ~debian/.vnc/password (0600) so it can be compared.
set -euo pipefail

VNC_PORT=5901
NB_IFACE=wt0

# All in main(), started with stdin from /dev/null: the script itself arrives on stdin, so
# nothing it runs (apt, npm, installers) may read from there.
main() {
  local user=debian home
  home=$(getent passwd "$user" | cut -d: -f6)

  # Desktop + VNC. No screen locker: debian has no password to unlock it with.
  local pkgs=(tigervnc-standalone-server tigervnc-tools xfce4 xfce4-terminal dbus-x11
              dbus-user-session firefox-esr fonts-dejavu nftables)
  local missing=() p
  for p in "${pkgs[@]}"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'ok installed' || missing+=("$p")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${missing[@]}"
    echo "installed ${missing[*]}"
  fi

  # SSH: Debian's OpenSSH; add keys from ssh_public_keys that cloud-init didn't (VM older
  # than the key).
  local ak="$home/.ssh/authorized_keys" k
  install -d -m 700 -o "$user" -g "$user" "$home/.ssh"
  touch "$ak"; chown "$user:$user" "$ak"; chmod 600 "$ak"
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    grep -qxF -- "$k" "$ak" || { printf '%s\n' "$k" >>"$ak"; echo "added SSH key ${k:0:40}..."; }
  done <<<"${SSH_KEYS:-}"

  # VNC password from OpenBao; VNC authentication uses its first 8 characters.
  local vnc_restart=0
  install -d -m 700 -o "$user" -g "$user" "$home/.vnc"
  if [ -n "${VNC_PASSWORD:-}" ] && [ "$(cat "$home/.vnc/password" 2>/dev/null)" != "$VNC_PASSWORD" ]; then
    printf '%s\n' "$VNC_PASSWORD" >"$home/.vnc/password"
    printf '%s\n' "$VNC_PASSWORD" | tigervncpasswd -f >"$home/.vnc/passwd"
    chown "$user:$user" "$home/.vnc/password" "$home/.vnc/passwd"
    chmod 600 "$home/.vnc/password" "$home/.vnc/passwd"
    vnc_restart=1
    echo "VNC password set"
  fi
  [ -s "$home/.vnc/passwd" ] || { echo "no VNC password yet" >&2; exit 1; }

  local changed=0
  put() { # put <path> <mode>: install stdin there if it differs
    local tmp; tmp=$(mktemp)
    cat >"$tmp"
    if ! cmp -s "$tmp" "$1"; then install -m "$2" "$tmp" "$1"; changed=1; fi
    rm -f "$tmp"
  }

  # VNC only from NetBird (and the VM itself). NetBird's own policy then decides which
  # peers get through (agent-users, terraform/netbird/agent-access.tf).
  put /etc/agent-vnc.nft 644 <<EOF
table inet agent_vnc
delete table inet agent_vnc
table inet agent_vnc {
  chain input {
    type filter hook input priority filter; policy accept;
    tcp dport $VNC_PORT iifname { "lo", "$NB_IFACE" } accept
    tcp dport $VNC_PORT drop
  }
}
EOF
  put /etc/systemd/system/agent-vnc-firewall.service 644 <<'EOF'
[Unit]
Description=Allow VNC only over NetBird
Before=agent-vnc.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/agent-vnc.nft
ExecStop=/usr/sbin/nft delete table inet agent_vnc

[Install]
WantedBy=multi-user.target
EOF
  put /etc/systemd/system/agent-vnc.service 644 <<EOF
[Unit]
Description=VNC X server :1 for $user
Requires=agent-vnc-firewall.service
After=network.target agent-vnc-firewall.service

[Service]
User=$user
ExecStart=/usr/bin/Xtigervnc :1 -rfbport $VNC_PORT -SecurityTypes VncAuth -PasswordFile $home/.vnc/passwd -geometry 1920x1080 -depth 24 -desktop $(hostname) -nolisten tcp -AlwaysShared
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  put /etc/systemd/system/agent-desktop.service 644 <<EOF
[Unit]
Description=XFCE session on VNC :1
BindsTo=agent-vnc.service
After=agent-vnc.service

[Service]
User=$user
PAMName=login
WorkingDirectory=$home
Environment=DISPLAY=:1
ExecStartPre=/bin/sh -c 'for i in \$(seq 1 40); do [ -S /tmp/.X11-unix/X1 ] && exit 0; sleep 0.25; done; exit 1'
ExecStart=/usr/bin/dbus-run-session /usr/bin/startxfce4
Restart=always
RestartSec=3

[Install]
WantedBy=agent-vnc.service
EOF
  if [ "$changed" = 1 ]; then
    systemctl daemon-reload
    systemctl enable agent-vnc-firewall.service agent-vnc.service agent-desktop.service >/dev/null 2>&1
    systemctl restart agent-vnc-firewall.service agent-vnc.service agent-desktop.service
    echo "VNC desktop on :$VNC_PORT (NetBird only)"
  elif [ "$vnc_restart" = 1 ]; then
    systemctl restart agent-vnc.service agent-desktop.service
  else
    systemctl start agent-vnc-firewall.service agent-vnc.service agent-desktop.service
  fi

  # Claude Code, per user in ~/.local/bin; it updates itself.
  if [ ! -x "$home/.local/bin/claude" ]; then
    runuser -u "$user" -- env HOME="$home" bash -c 'cd && curl -fsSL https://claude.ai/install.sh | bash' >/dev/null
    echo "installed Claude Code"
  fi

  # Claude Code sign-in: the long-lived token goes in ~/.agent-env (0600), sourced at the top
  # of ~/.bashrc so it also applies to non-interactive SSH commands. Removed from OpenBao:
  # removed here.
  local envf="$home/.agent-env"
  if [ -n "${CLAUDE_OAUTH_TOKEN:-}" ]; then
    local want; want=$(printf 'export CLAUDE_CODE_OAUTH_TOKEN=%q' "$CLAUDE_OAUTH_TOKEN")
    if [ "$(cat "$envf" 2>/dev/null)" != "$want" ]; then
      (umask 077; printf '%s\n' "$want" >"$envf"); chown "$user:$user" "$envf"
      echo "Claude Code token set"
    fi
  elif [ -e "$envf" ]; then
    rm -f "$envf"; echo "Claude Code token removed"
  fi
  local hook='[ -r ~/.agent-env ] && . ~/.agent-env  # homelab agent-workstation'
  if ! grep -qxF -- "$hook" "$home/.bashrc" 2>/dev/null; then
    { printf '%s\n' "$hook"; cat "$home/.bashrc" 2>/dev/null || true; } >"$home/.bashrc.new"
    mv "$home/.bashrc.new" "$home/.bashrc"; chown "$user:$user" "$home/.bashrc"
  fi

  # Codex sign-in: seed ~/.codex/auth.json once. Codex refreshes it in place afterwards, so an
  # existing file is never overwritten (delete it on the VM to re-seed from OpenBao).
  if [ -n "${CODEX_AUTH_JSON:-}" ] && [ ! -s "$home/.codex/auth.json" ]; then
    install -d -m 700 -o "$user" -g "$user" "$home/.codex"
    (umask 077; printf '%s\n' "$CODEX_AUTH_JSON" >"$home/.codex/auth.json")
    chown "$user:$user" "$home/.codex/auth.json"
    echo "Codex auth.json seeded"
  fi

  # OpenAI Codex CLI, system-wide. Update by hand: sudo npm install -g @openai/codex@latest
  if ! command -v codex >/dev/null; then
    npm install -g --silent @openai/codex >/dev/null
    echo "installed Codex CLI"
  fi
}

main "$@" </dev/null
