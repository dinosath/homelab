# https://vault.deskminix300.homelab.nb.dinosath.dev -> OpenBao, through the NetBird reverse
# proxy. The name is publicly reachable, so NetBird SSO is required before any request gets
# to OpenBao, and only for users in the openbao-users group. OpenBao's own login still applies.
resource "netbird_reverse_proxy_service" "vault" {
  name    = var.vault_domain
  domain  = var.vault_domain
  enabled = true

  targets = [{
    target_id   = netbird_network_resource.openbao.id
    target_type = "host"
    protocol    = "https"
    port        = 8200
    enabled     = true
    options = {
      # OpenBao's certificate is signed by the runner's private CA, which the proxy can't be
      # given. The hop is still TLS, inside the NetBird tunnel and then the LAN.
      skip_tls_verify = true
    }
  }]

  auth = {
    bearer_auth = {
      enabled             = true
      distribution_groups = [netbird_group.openbao_users.id]
    }
  }
}
