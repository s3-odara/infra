mock_provider "incus" {}

run "plan" {
  command = plan

  assert {
    condition = alltrue([
      for name in keys(local.guests) : alltrue([
        for denied in [
          "10.0.0.0-10.77.2.255",
          "10.77.4.0-10.255.255.255",
          "100.64.0.0/10",
          "169.254.0.0/16",
          "172.16.0.0/12",
          "192.168.0.0/16",
          "224.0.0.0/4",
          "240.0.0.0/4",
          ] : contains([
            for rule in incus_network_acl.guest[name].egress :
            rule.destination if rule.action == "drop"
        ], denied)
      ])
    ])
    error_message = "Every guest must block link-local, RFC1918, CGNAT, multicast, and reserved egress."
  }

  assert {
    condition = alltrue([
      for name in keys(local.guests) : alltrue([
        for dev in incus_instance.guest[name].device :
        dev.properties["security.ipv4_filtering"] == "true" &&
        dev.properties["security.ipv6_filtering"] == "true"
        if dev.name == "eth0"
      ])
    ])
    error_message = "Every guest eth0 must enable IPv4 and IPv6 filtering."
  }

  assert {
    condition = alltrue([
      for dev in incus_profile.default.device :
      dev.properties["security.ipv4_filtering"] == "true" &&
      dev.properties["security.ipv6_filtering"] == "true" &&
      dev.properties["security.acls.default.ingress.action"] == "reject" &&
      dev.properties["security.acls.default.egress.action"] == "drop"
      if dev.name == "eth0"
    ])
    error_message = "Default profile eth0 must fail closed with IP filtering and default-deny ACL actions."
  }

  assert {
    condition = alltrue([
      for name in ["knot", "radicale"] :
      !contains(keys(local.guests), name) || contains([
        for rule in incus_network_acl.guest[name].egress :
        rule.destination if rule.action == "drop"
      ], "${cidrhost(local.network_ipv4, 2)}-${cidrhost(local.network_ipv4, -1)}")
    ])
    error_message = "Isolated guests must not initiate connections to other bridge guests."
  }

  assert {
    condition = !contains(keys(local.guests), "wireguard") || toset(local.guest_allowed_bridge_ids["wireguard"]) == toset(concat(
      [1],
      [
        for name, guest in local.guests : guest.host_id
        if name != "wireguard" && length(guest.public_ports) > 0
      ],
    ))
    error_message = "WireGuard may only hairpin to public-facing guests and must block all private-only backends."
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
        "${cidrhost(local.network_ipv4, 16)}-${cidrhost(local.network_ipv4, 17)}",
        "${cidrhost(local.network_ipv4, 19)}-${cidrhost(local.network_ipv4, -1)}",
      ]),
      false,
    )
    error_message = "Radicale must use .18 and nginx must not block its backend."
  }

  assert {
    condition = !contains(keys(local.guests), "rtc") || try(
      !contains(local.guest_allowed_bridge_ids["rtc"], local.guests.rtc.host_id),
      false,
    )
    error_message = "RTC relay traffic stays inside the guest and must not require a self-hairpin ACL exception."
  }

  assert {
    condition = !contains(keys(local.guests), "rtc") || try(alltrue([
      for range in [
        local.guests.rtc.public_udp_port_ranges.relay,
        local.guests.rtc.public_udp_port_ranges.media,
      ] :
      anytrue([
        for rule in incus_network_acl.guest["rtc"].ingress :
        rule.action == "allow" && rule.protocol == "udp" && rule.destination_port == "${range.start}-${range.end}"
        ]) && anytrue([
        for port in incus_network_forward.public.ports :
        port.protocol == "udp" && port.target_address == local.guests.rtc.ipv4 &&
        port.listen_port == "${range.start}-${range.end}" && port.target_port == port.listen_port
      ])
    ]), false)
    error_message = "Both RTC relay and media UDP ranges must be defined, allowed by the RTC ingress ACL, and forwarded without changing ports."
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
