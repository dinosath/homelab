# Your own devices reach the agent VMs over NetBird: SSH (22) and the VNC desktop on the
# agent_workstations (5901, see bootstrap/agent-workstation.sh). Two ways in:
#   - agent-users: every device of the NetBird users in agent_user_emails (OpenBao
#     runner/netbird, key agent_user_emails), kept in sync on
#     each reconcile (a new laptop joins within 10 minutes of its first login).
#   - agent-users-manual: add any other device by hand in the dashboard; left alone here.

data "netbird_user" "agent_users" {
  for_each = toset(var.agent_user_emails)
  email    = each.value
}

data "netbird_peers" "agent_users" {
  for_each = data.netbird_user.agent_users
  user_id  = each.value.id
}

resource "netbird_group" "agent_users" {
  name  = "agent-users"
  peers = sort(distinct(flatten([for p in data.netbird_peers.agent_users : p.ids == null ? [] : p.ids])))
  lifecycle {
    ignore_changes = [resources]
  }
}

resource "netbird_group" "agent_users_manual" {
  name = "agent-users-manual"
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
    sources       = [netbird_group.agent_users.id, netbird_group.agent_users_manual.id]
    destinations  = [netbird_group.paperclip_agents.id]
  }
}
