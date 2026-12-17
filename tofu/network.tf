resource "incus_network" "incusbr0" {
  name = "incusbr0"
  type = "bridge"

  description = "Managed bridge for service containers"

  lifecycle {
    precondition {
      condition     = can(regex("^fd[0-9a-f]{2}(:[0-9a-f]{1,4}){3}::1/64$", local.network_ipv6))
      error_message = "network_ipv6 must be a ULA /64 with the gateway at ::1, spelled as fdxx:x:x:x::1/64."
    }
  }

  config = {
    "ipv4.address"       = local.network_ipv4
    "ipv4.nat"           = "true"
    "ipv4.dhcp"          = "true"
    "ipv4.firewall"      = "true"
    "ipv6.address"       = local.network_ipv6
    "ipv6.nat"           = "true"
    "ipv6.firewall"      = "true"
    "ipv6.dhcp"          = "true"
    "ipv6.dhcp.stateful" = "true"
  }
}
