locals {
  public_ports = flatten([
    for guest_name, guest in local.guests : [
      for port in guest.public_ports : {
        guest    = guest_name
        protocol = port.protocol
        port     = port.port
      }
    ]
  ])
}

resource "incus_network_forward" "public" {
  for_each = {
    ipv4 = local.public_ipv4
    ipv6 = local.public_ipv6
  }

  project        = "default"
  network        = incus_network.incusbr0.name
  listen_address = each.value

  ports = [
    for port in local.public_ports : {
      description    = port.guest
      protocol       = port.protocol
      listen_port    = tostring(port.port)
      target_address = local.guests[port.guest][each.key]
      target_port    = tostring(port.port)
    }
  ]
}

moved {
  from = incus_network_forward.public
  to   = incus_network_forward.public["ipv4"]
}

moved {
  from = incus_network_forward.public_ipv6
  to   = incus_network_forward.public["ipv6"]
}
