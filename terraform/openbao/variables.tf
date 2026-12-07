variable "proxmox_url" {
  type = string
}

variable "proxmox_api_token" {
  type      = string
  sensitive = true
}

variable "proxmox_node" {
  description = "Proxmox node name; set TF_VAR_proxmox_node in .env"
  type        = string
}

variable "openbao_bridge" {
  type    = string
  default = "vmbr1"
}

variable "openbao_gateway" {
  description = "The host's address on the private bridge"
  type        = string
  default     = "10.10.10.1"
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
  default = "10.10.10.2"
}
