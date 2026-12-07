# Access to OpenBao over NetBird. OpenBao is reached through port 8200 of the Proxmox host,
# which is already a NetBird peer: no Network or route needed, only a policy
# (openbao-users -> that peer, TCP 8200). Own state; applied by bootstrap/reconcile.sh once a
# NetBird token is stored in OpenBao.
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

# The Proxmox host.
data "netbird_peer" "host" {
  name = coalesce(var.netbird_peer, var.proxmox_node)
}

# Add your devices to this group in the NetBird dashboard; Terraform leaves its members alone.
resource "netbird_group" "openbao_users" {
  name = "openbao-users"
  lifecycle {
    ignore_changes = [peers, resources]
  }
}

resource "netbird_group" "openbao_service" {
  name  = "openbao-service"
  peers = [data.netbird_peer.host.id]
  lifecycle {
    ignore_changes = [resources]
  }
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
