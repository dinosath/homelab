# Paperclip (on the cloud-iac VPS) SSHes to the agent VMs over NetBird. Each agent VM is
# its own NetBird peer, enrolled by ansible/playbooks/reconcile.yml with agent_setup_key below; the
# VPS joins with paperclip_control_setup_key. Only TCP 22, only VPS -> agents.

# Agent VMs land here through the setup key's auto_groups.
resource "netbird_group" "paperclip_agents" {
  name = "paperclip-agents"
  lifecycle {
    ignore_changes = [peers, resources]
  }
}

# The VPS (Paperclip control plane) lands here through its setup key.
resource "netbird_group" "paperclip_control" {
  name = "paperclip-control"
  lifecycle {
    ignore_changes = [peers, resources]
  }
}

resource "netbird_policy" "paperclip_ssh" {
  name        = "paperclip-control to paperclip-agents"
  description = "Paperclip runs agents over SSH: only TCP 22, one direction"
  enabled     = true

  rule {
    name          = "paperclip-ssh"
    action        = "accept"
    protocol      = "tcp"
    ports         = ["22"]
    bidirectional = false
    enabled       = true
    sources       = [netbird_group.paperclip_control.id]
    destinations  = [netbird_group.paperclip_agents.id]
  }
}

# Used by the runner on every agent VM that isn't enrolled yet (also after a rebuild), so it
# is reusable and doesn't expire. It only grants membership of paperclip-agents, which
# no policy here lets reach anything. Lives in this state on the runner, never in Git.
resource "netbird_setup_key" "agents" {
  name           = "homelab agent VMs"
  type           = "reusable"
  auto_groups    = [netbird_group.paperclip_agents.id]
  ephemeral      = false
  expiry_seconds = 0
}

# Superseded by netbird_setup_key.vps below; kept because reconcile never deletes. Its
# one-off key expires 30 days after creation. Remove it together with its output by hand.
resource "netbird_setup_key" "paperclip_control" {
  name           = "paperclip VPS"
  type           = "one-off"
  auto_groups    = [netbird_group.paperclip_control.id]
  ephemeral      = false
  expiry_seconds = 2592000
}

# For the VPS: cloud-iac's `netbird` Ansible role joins with it (production secret
# NETBIRD_SETUP_KEY), also after a rebuild, so it is reusable. It only grants membership of
# paperclip-control, which reaches nothing but the agents' TCP 22. Doesn't expire: if it
# leaks, revoke it in the dashboard and `tofu state rm netbird_setup_key.vps` for a new one.
resource "netbird_setup_key" "vps" {
  name           = "cloud-iac VPS"
  type           = "reusable"
  auto_groups    = [netbird_group.paperclip_control.id]
  ephemeral      = false
  expiry_seconds = 0
}

output "vps_setup_key" {
  value     = netbird_setup_key.vps.key
  sensitive = true
}

output "agent_setup_key" {
  value     = netbird_setup_key.agents.key
  sensitive = true
}

output "paperclip_control_setup_key" {
  value     = netbird_setup_key.paperclip_control.key
  sensitive = true
}
