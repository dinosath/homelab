#!/bin/sh
# Fresh Proxmox VE host -> homelab. Run as root on the host:
#   curl -fsSL https://raw.githubusercontent.com/dinosath/homelab/main/bootstrap/install.sh | sh
# Only gets mise and this repo; the install itself is ansible/playbooks/install.yml.
set -eu
apt-get update -qq && apt-get install -y -qq git curl python3-venv >/dev/null
command -v mise >/dev/null || [ -x /root/.local/bin/mise ] || curl -fsSL https://mise.run | sh
export PATH="/root/.local/bin:$PATH"
[ -d /root/homelab/.git ] || git clone -q --branch "${HOMELAB_BRANCH:-main}" "${REPO_URL:-https://github.com/dinosath/homelab.git}" /root/homelab
cd /root/homelab && mise trust -q mise.toml
# The host only needs Ansible; the runner gets the rest.
MISE_DISABLE_TOOLS=opentofu,kubectl,talosctl,helm exec mise run install
