mock_provider "incus" {}

run "plan" {
  command = plan

  assert {
    condition = alltrue([
      for name in keys(local.guests) : contains([
        for rule in incus_network_acl.guest[name].egress : rule.destination
      ], "169.254.0.0/16")
    ])
    error_message = "Every guest must block link-local/metadata egress."
  }

  assert {
    condition = alltrue([
      for name in ["knot", "radicale", "wireguard"] :
      !contains(keys(local.guests), name) || contains([
        for rule in incus_network_acl.guest[name].egress :
        rule.destination if rule.action == "drop"
      ], "${cidrhost(local.network_ipv4, 2)}-${cidrhost(local.network_ipv4, -1)}")
    ])
    error_message = "Isolated guests must not initiate connections to other bridge guests."
  }

  assert {
    condition = !contains(keys(local.guests), "radicale") || try(
      length(local.guests.radicale.public_ports) == 0 &&
      length(incus_network_acl.guest["radicale"].ingress) == 1 &&
      alltrue([
        for rule in incus_network_acl.guest["radicale"].ingress :
        rule.action == "allow" &&
        rule.protocol == "tcp" &&
        rule.destination_port == "5232" &&
        rule.source == "${local.guests.nginx.ipv4}/32"
      ]),
      false,
    )
    error_message = "Radicale must accept only TCP 5232 from nginx, with no public forwards."
  }

  assert {
    condition = !contains(keys(local.guests), "radicale") || try(
      local.guests.radicale.ipv4 == cidrhost(local.network_ipv4, 18) &&
      toset(local.guest_bridge_denied_egress["nginx"]) == toset([
        cidrhost(local.network_ipv4, 0),
        "${cidrhost(local.network_ipv4, 2)}-${cidrhost(local.network_ipv4, 9)}",
        "${cidrhost(local.network_ipv4, 12)}-${cidrhost(local.network_ipv4, 13)}",
        cidrhost(local.network_ipv4, 17),
        "${cidrhost(local.network_ipv4, 19)}-${cidrhost(local.network_ipv4, -1)}",
      ]),
      false,
    )
    error_message = "Radicale must use .18 and nginx must not block its backend."
  }

  assert {
    condition = length(distinct([
      for guest in values(local.guests) : guest.ipv4
    ])) == length(local.guests)
    error_message = "Guest IP addresses must be unique."
  }

  assert {
    condition = length(distinct(flatten([
      for guest in values(local.guests) : [
        for port in guest.public_ports : "${port.protocol}:${port.port}"
      ]
      ]))) == length(flatten([
      for guest in values(local.guests) : guest.public_ports
    ]))
    error_message = "Public protocol and port combinations must be unique."
  }
}
