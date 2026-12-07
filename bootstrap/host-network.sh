#!/usr/bin/env bash
# Runs ON THE PROXMOX HOST, fed over SSH by reconcile.sh; idempotent.
# OpenBao's LXC is on the private bridge (created by terraform/openbao). This adds:
#   - outbound NAT, so the LXC can reach package mirrors and the Kubernetes API
#   - port 8200 on the host, forwarded to the LXC (TLS passes through untouched)
set -euo pipefail
TARGET="${1:?usage: host-network.sh <openbao ip> [subnet]}"
SUBNET="${2:-10.10.10.0/24}"
changed=0
write() { # write <path>, content on stdin
  local new; new=$(cat)
  [ "$(cat "$1" 2>/dev/null)" = "$new" ] && return 0
  printf '%s\n' "$new" > "$1"
  changed=1
}

write /etc/sysctl.d/90-homelab-openbao.conf <<CONF
net.ipv4.ip_forward = 1
CONF

write /etc/systemd/system/homelab-openbao-nat.service <<CONF
[Unit]
Description=Outbound NAT for the private OpenBao bridge
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'iptables -t nat -C POSTROUTING -s $SUBNET ! -d $SUBNET -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s $SUBNET ! -d $SUBNET -j MASQUERADE'
ExecStop=/bin/sh -c 'iptables -t nat -D POSTROUTING -s $SUBNET ! -d $SUBNET -j MASQUERADE || true'

[Install]
WantedBy=multi-user.target
CONF

write /etc/systemd/system/homelab-openbao.socket <<CONF
[Unit]
Description=Port 8200 of this host, forwarded to OpenBao

[Socket]
ListenStream=0.0.0.0:8200

[Install]
WantedBy=sockets.target
CONF

write /etc/systemd/system/homelab-openbao.service <<CONF
[Unit]
Description=Forward to OpenBao at $TARGET:8200
Requires=homelab-openbao.socket
After=homelab-openbao.socket

[Service]
ExecStart=/usr/lib/systemd/systemd-socket-proxyd $TARGET:8200
DynamicUser=yes
CONF

sysctl -q -p /etc/sysctl.d/90-homelab-openbao.conf
if [ "$changed" = 1 ]; then
  systemctl daemon-reload
  systemctl stop homelab-openbao.service homelab-openbao.socket 2>/dev/null || true
  systemctl restart homelab-openbao-nat.service
  echo "host network: NAT and port 8200 forward updated"
fi
systemctl enable -q --now homelab-openbao-nat.service homelab-openbao.socket
