variable "host" {
  type = string

  validation {
    condition     = contains(keys(jsondecode(file("${path.module}/../topology.json")).hosts), var.host)
    error_message = "host must be defined in topology.json."
  }
}

locals {
  topology = jsondecode(file("${path.module}/../topology.json"))

  network_ipv4  = local.topology.network_ipv4
  default_image = local.topology.default_image
  host_config   = local.topology.hosts[var.host]
  public_ipv4   = local.host_config.public_ipv4
  public_ipv6   = local.host_config.public_ipv6
  network_ipv6  = local.topology.network_ipv6

  all_guests = {
    for name, guest in local.topology.guests : name => merge(
      {
        image                = local.default_image
        ipv4                 = cidrhost(local.network_ipv4, guest.host_id)
        ipv6                 = cidrhost(local.network_ipv6, guest.host_id)
        private_ports        = []
        allowed_egress_peers = []
      },
      guest,
      {
        public_ports = concat(try(guest.public_ports, []), [
          for range in values(try(guest.public_udp_port_ranges, {})) : {
            protocol = "udp"
            port     = "${range.start}-${range.end}"
          }
        ])
      },
    )
  }

  guests = {
    for name in local.host_config.guests : name => local.all_guests[name]
  }

  base_eth0_properties = {
    network                                = incus_network.incusbr0.name
    "security.ipv4_filtering"              = "true"
    "security.ipv6_filtering"              = "true"
    "security.acls.default.ingress.action" = "reject"
  }
}
