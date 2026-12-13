# Your own devices reach the agent VMs over NetBird: SSH (22) and the VNC desktop on the
# agent_workstations (5901, see bootstrap/agent-workstation.sh). Add your devices to
# agent-users in the NetBird dashboard; Terraform leaves its members alone.
resource "netbird_group" "agent_users" {
  name = "agent-users"
  lifecycle {
    ignore_changes = [peers, resources]
  }
}

resource "netbird_policy" "agent_users" {
  name        = "agent-users to paperclip-agents"
  description = "SSH and VNC to the agent VMs, one direction"
  enabled     = true

  rule {
    name          = "agent-ssh-vnc"
    action        = "accept"
    protocol      = "tcp"
    ports         = ["22", "5901"]
    bidirectional = false
    enabled       = true
    sources       = [netbird_group.agent_users.id]
    destinations  = [netbird_group.paperclip_agents.id]
  }
}
