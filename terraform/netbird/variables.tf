variable "netbird_token" {
  description = "NetBird API token (service user). Runner env only, never Git."
  type        = string
  sensitive   = true
}

variable "netbird_management_url" {
  description = "NetBird management API; change for a self-hosted management server"
  type        = string
  default     = "https://api.netbird.io"
}

variable "proxmox_node" {
  description = "Proxmox node name; set TF_VAR_proxmox_node in .env"
  type        = string
}

variable "base_domain" {
  description = "Your domain, e.g. example.com; set TF_VAR_base_domain in .env"
  type        = string
}

variable "netbird_router_peer" {
  description = "Name of the NetBird peer that routes to the LAN; empty: the Proxmox node name"
  type        = string
  default     = ""
}

variable "openbao_ip" {
  type    = string
  default = "192.168.1.161"
}

variable "vault_domain" {
  description = "Public name of the OpenBao reverse-proxy service; empty: vault.<node>.nb.<base_domain>"
  type        = string
  default     = ""
}

variable "vault_sso_group_ids" {
  description = "NetBird group IDs allowed through SSO on the vault URL; empty: any account user"
  type        = list(string)
  default     = []
}
