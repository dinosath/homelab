variable "proxmox_url" {
  type = string
}

variable "proxmox_api_token" {
  type      = string
  sensitive = true
}

variable "proxmox_node" {
  type    = string
  default = "deskminix300"
}

variable "network_bridge" {
  type    = string
  default = "vmbr0"
}

variable "network_gateway" {
  type    = string
  default = "192.168.1.1"
}

variable "storage_pool" {
  type    = string
  default = "local-lvm"
}

variable "ssh_public_keys" {
  type = list(string)
}

variable "openbao_vmid" {
  type    = number
  default = 111
}

variable "openbao_ip" {
  type    = string
  default = "192.168.1.161"
}
