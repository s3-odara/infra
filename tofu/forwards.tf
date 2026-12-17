locals {
  public_ports = flatten([
    for guest_name, guest in local.guests : [
      for port in guest.public_ports : {
        guest       = guest_name
        protocol    = port.protocol
        port        = port.port
        target_ipv4 = guest.ipv4
        target_ipv6 = guest.ipv6
      }
    ]
  ])
}

resource "incus_network_forward" "public" {
  project        = "default"
  network        = incus_network.incusbr0.name
  listen_address = local.public_ipv4

  ports = [
    for port in local.public_ports : {
      description    = port.guest
      protocol       = port.protocol
      listen_port    = tostring(port.port)
      target_address = port.target_ipv4
      target_port    = tostring(port.port)
    }
  ]
}

resource "incus_network_forward" "public_ipv6" {
  project        = "default"
  network        = incus_network.incusbr0.name
  listen_address = local.public_ipv6

  ports = [
    for port in local.public_ports : {
      description    = port.guest
      protocol       = port.protocol
      listen_port    = tostring(port.port)
      target_address = port.target_ipv6
      target_port    = tostring(port.port)
    }
  ]
}
