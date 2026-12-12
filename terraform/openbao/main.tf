# OpenBao's LXC. A separate OpenTofu root with its own state, so destroying or rebuilding the
# Talos cluster (terraform/) can never touch the secrets store. bootstrap/openbao.sh installs
# and configures OpenBao inside it.
terraform {
  required_version = ">= 1.5.0"
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.66.0"
    }
  }
  backend "local" {
    path = "terraform.tfstate"
  }
}

provider "proxmox" {
  endpoint  = var.proxmox_url
  api_token = var.proxmox_api_token
  insecure  = true
}

resource "proxmox_virtual_environment_download_file" "debian_ct" {
  content_type        = "vztmpl"
  datastore_id        = "local"
  node_name           = var.proxmox_node
  url                 = "http://download.proxmox.com/images/system/debian-13-standard_13.6-1_amd64.tar.zst"
  overwrite           = false
  overwrite_unmanaged = true
}

# Private bridge inside the host: no physical port, so the LXC has no address on the LAN.
# ansible/playbooks/reconcile.yml adds its outbound NAT and the host's port 8200 forward.
resource "proxmox_virtual_environment_network_linux_bridge" "openbao" {
  node_name = var.proxmox_node
  name      = var.openbao_bridge
  address   = "${var.openbao_gateway}/24"
  comment   = "OpenBao private network (homelab repo)"
}

resource "proxmox_virtual_environment_container" "openbao" {
  node_name     = var.proxmox_node
  vm_id         = var.openbao_vmid
  unprivileged  = true
  start_on_boot = true
  tags          = ["openbao", "secrets"]
  description   = "OpenBao (secrets store). Managed from the homelab repo; holds all secrets: back it up."

  features {
    nesting = true
  }

  # The Proxmox GUI console opens a root shell without a login prompt.
  console {
    type = "shell"
  }

  cpu {
    cores = 1
  }

  memory {
    dedicated = 1024
  }

  disk {
    datastore_id = var.storage_pool
    size         = 8
  }

  network_interface {
    name   = "eth0"
    bridge = proxmox_virtual_environment_network_linux_bridge.openbao.name
  }

  operating_system {
    template_file_id = proxmox_virtual_environment_download_file.debian_ct.id
    type             = "debian"
  }

  initialization {
    hostname = "openbao"
    ip_config {
      ipv4 {
        address = "${var.openbao_ip}/24"
        gateway = var.openbao_gateway
      }
    }
    dns {
      servers = ["1.1.1.1", "8.8.8.8"]
    }
    user_account {
      keys = var.ssh_public_keys
    }
  }

  lifecycle {
    prevent_destroy = true
    # Proxmox reports a blank search domain after a network change; without ignoring it every
    # reconcile would "fix" it and reboot the LXC.
    ignore_changes = [
      operating_system[0].template_file_id,
      initialization[0].user_account,
      initialization[0].dns[0].domain,
    ]
  }
}

output "openbao_ip" {
  value = var.openbao_ip
}
