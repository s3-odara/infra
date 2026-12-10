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

  all_guests = {
    for name, guest in local.topology.guests : name => merge(
      {
        image                = local.default_image
        ipv4                 = cidrhost(local.network_ipv4, guest.host_id)
        public_ports         = []
        private_ports        = []
        allowed_egress_peers = []
        extra_denied_egress  = []
      },
      guest,
    )
  }

  guests = {
    for name in local.host_config.guests : name => local.all_guests[name]
  }
}
