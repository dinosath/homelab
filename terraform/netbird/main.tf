# Private access to OpenBao over NetBird: a Network with OpenBao's address as its only
# resource, the Proxmox host as routing peer, and one policy (openbao-users -> TCP 8200).
# Nothing is published to the internet. Own state; applied by bootstrap/reconcile.sh only
# when TF_VAR_netbird_token is set in the runner's /etc/homelab/env.
terraform {
  required_version = ">= 1.5.0"
  required_providers {
    netbird = {
      source  = "netbirdio/netbird"
      version = "0.0.11"
    }
  }
  backend "local" {
    path = "terraform.tfstate"
  }
}

locals {
  vault_domain = coalesce(var.vault_domain, "vault.${var.proxmox_node}.nb.${var.base_domain}")
}

provider "netbird" {
  token          = var.netbird_token
  management_url = var.netbird_management_url
}

# The Proxmox host, already a NetBird peer on the same LAN as OpenBao.
data "netbird_peer" "router" {
  name = coalesce(var.netbird_router_peer, var.proxmox_node)
}

# Add your devices to this group in the NetBird dashboard; Terraform leaves its members alone.
resource "netbird_group" "openbao_users" {
  name = "openbao-users"
  lifecycle {
    ignore_changes = [peers, resources]
  }
}

resource "netbird_group" "openbao_service" {
  name = "openbao-service"
  lifecycle {
    ignore_changes = [peers, resources]
  }
}

resource "netbird_network" "homelab" {
  name        = "homelab-services"
  description = "Homelab services reachable over NetBird (managed by Terraform)"
}

resource "netbird_network_resource" "openbao" {
  network_id  = netbird_network.homelab.id
  name        = "openbao"
  description = "OpenBao LXC (HTTPS on 8200)"
  address     = "${var.openbao_ip}/32"
  groups      = [netbird_group.openbao_service.id]
  enabled     = true
}

resource "netbird_network_router" "proxmox" {
  network_id = netbird_network.homelab.id
  peer       = data.netbird_peer.router.id
  masquerade = true
  metric     = 9999
  enabled    = true
}

resource "netbird_policy" "openbao" {
  name        = "openbao-users to OpenBao"
  description = "Only TCP 8200, one direction"
  enabled     = true

  rule {
    name          = "openbao-https"
    action        = "accept"
    protocol      = "tcp"
    ports         = ["8200"]
    bidirectional = false
    enabled       = true
    sources       = [netbird_group.openbao_users.id]
    destinations  = [netbird_group.openbao_service.id]
  }
}
