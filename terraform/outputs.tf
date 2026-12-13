output "talos_nodes" {
  value = { for k, n in local.talos_nodes : k => n.ip }
}

output "agent_vms" {
  value = { for i, ip in var.agent_ips : "agent-${i + 1}" => ip }
}

output "agent_ssh_keys" {
  value = var.ssh_public_keys
}

output "agent_workstations" {
  value = { for i, ip in var.agent_ips : "agent-${i + 1}" => ip if var.agent_workstations == null || contains(var.agent_workstations == null ? [] : var.agent_workstations, "agent-${i + 1}") }
}

output "kubeconfig" {
  value     = talos_cluster_kubeconfig.this.kubeconfig_raw
  sensitive = true
}

output "talosconfig" {
  value     = data.talos_client_configuration.this.talos_config
  sensitive = true
}
