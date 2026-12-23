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
    condition = alltrue(flatten([
      for name in ["knot"] : [
        for network in [local.network_ipv4, local.network_ipv6] :
        length(setsubtract(toset([
          cidrhost(network, 0),
          "${cidrhost(network, 2)}-${cidrhost(network, -1)}",
          ]), toset(flatten([
            for rule in incus_network_acl.guest[name].egress : split(",", rule.destination)
            if rule.action == "drop" && rule.state == "enabled" && contains([null, ""], rule.protocol)
        ])))) == 0
      ] if contains(keys(local.guests), name)
    ]))
    error_message = "Isolated guests must not initiate connections to other bridge guests over IPv4 or IPv6."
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
    condition = alltrue([
      for name, ports in { dav = ["4000"], push = ["8080", "8082", "8083"] } : try(
        length(local.guests[name].public_ports) == 0 &&
        toset([for rule in incus_network_acl.guest[name].ingress : rule.destination_port]) == toset(ports) &&
        alltrue([
          for rule in incus_network_acl.guest[name].ingress :
          rule.action == "allow" && rule.state == "enabled" && rule.protocol == "tcp" &&
          toset(split(",", rule.source)) == toset([
            "${local.guests.nginx.ipv4}/32",
            "${local.guests.nginx.ipv6}/128",
          ])
        ]),
        false,
      )
    ])
    error_message = "DAV and Push must accept only their service ports over TCP from nginx, with no public forwards."
  }

  assert {
    # Compare both families against the same host-ID ranges in the planned ACL.
    # DAV at 18 and Push at 19 are allowed on every host.
    condition = try(
      local.guests.dav.ipv4 == cidrhost(local.network_ipv4, 18) &&
      local.guests.push.ipv4 == cidrhost(local.network_ipv4, 19) && alltrue([
        for network in [local.network_ipv4, local.network_ipv6] :
        toset(flatten([
          for rule in incus_network_acl.guest["nginx"].egress : [
            for destination in split(",", rule.destination) : destination
            if !strcontains(destination, "/") && (
              network == local.network_ipv6 ? strcontains(destination, ":") : anytrue([
                for endpoint in split("-", destination) : try(cidrcontains(network, endpoint), false)
              ])
            )
          ] if rule.action == "drop" && rule.state == "enabled"
          ])) == toset([
          for bounds in [[0, 0], [2, 9], [12, 13], [16, 17], [20, -1]] :
          bounds[0] == bounds[1] ? cidrhost(network, bounds[0]) : "${cidrhost(network, bounds[0])}-${cidrhost(network, bounds[1])}"
        ])
      ]),
      false,
    )
    error_message = "nginx must drop the bridge complement and leave permitted peers such as DAV and Push reachable over IPv4 and IPv6."
  }

  assert {
    condition = alltrue([
      for name in ["dav", "push"] : try(
        toset(local.guest_allowed_bridge_ids[name]) == toset([1, local.guests.nginx.host_id]) &&
        toset(local.guest_bridge_denied_egress[name].ipv4) == toset([
          for rule in incus_network_acl.guest[name].egress : rule.destination
          if rule.action == "drop" && rule.state == "enabled" &&
          contains(local.guest_bridge_denied_egress[name].ipv4, rule.destination)
        ]),
        false,
      )
      ]) && anytrue([
      for rule in incus_network_acl.guest["nginx"].ingress :
      rule.action == "allow" && rule.state == "enabled" && rule.protocol == "tcp" &&
      rule.destination_port == "443" && rule.source == null && rule.destination == null
    ])
    error_message = "DAV and Push must reach the existing nginx HTTPS ingress while other bridge peers remain blocked."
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
        for port in incus_network_forward.public["ipv4"].ports :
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
    condition = (
      incus_network.incusbr0.config["ipv6.address"] == local.network_ipv6 &&
      incus_network.incusbr0.config["ipv6.nat"] == "true" &&
      incus_network.incusbr0.config["ipv6.dhcp.stateful"] == "true"
    )
    error_message = "Every host must configure NAT and stateful DHCPv6 on the guest bridge."
  }

  assert {
    condition = alltrue([
      for family, address in { ipv4 = local.public_ipv4, ipv6 = local.public_ipv6 } :
      incus_network_forward.public[family].listen_address == address &&
      toset([
        for port in incus_network_forward.public[family].ports :
        "${port.description}:${port.protocol}:${port.listen_port}:${port.target_address}:${port.target_port}"
        ]) == toset([
        for port in local.public_ports :
        "${port.guest}:${port.protocol}:${port.port}:${local.guests[port.guest][family]}:${port.port}"
      ])
    ])
    error_message = "Both address families must forward the same public ports to the corresponding guest addresses."
  }

  assert {
    condition = alltrue(flatten([
      for name in keys(local.guests) : [
        for dev in incus_instance.guest[name].device :
        dev.properties["ipv6.address"] == local.guests[name].ipv6
        if dev.name == "eth0"
      ]
    ]))
    error_message = "Every guest must have its fixed IPv6 address on eth0."
  }

  assert {
    # Every parent of the bridge prefix, up to fc00::/7, must have its
    # other child denied. Check membership rather than the order of CIDRs.
    condition = alltrue([
      for bits in range(8, 65) : anytrue([
        for prefix in local.other_ula : tonumber(split("/", prefix)[1]) == bits &&
        cidrcontains("${cidrhost(local.network_ipv6, 1)}/${bits - 1}", prefix) &&
        !cidrcontains(prefix, cidrhost(local.network_ipv6, 1))
      ])
      ]) && alltrue([
      for acl in values(incus_network_acl.guest) : length(setsubtract(
        toset(concat(local.non_public_ipv6, local.other_ula)),
        toset(flatten([
          for rule in acl.egress : split(",", rule.destination)
          if rule.action == "drop" && rule.state == "enabled" && contains([null, ""], rule.protocol)
        ])),
      )) == 0
    ])
    error_message = "Every IPv6 guest ACL must drop all off-bridge ULA and special-use prefixes."
  }

  assert {
    condition = alltrue(flatten([
      for acl in values(incus_network_acl.guest) : [
        for probe in ["0000::/3", "64:ff9b::/96", "4000::/128", "8000::/128", "fec0::/128"] : anytrue([
          for rule in acl.egress : anytrue([
            for destination in split(",", rule.destination) :
            strcontains(destination, "/") && try(cidrcontains(destination, probe), false)
          ]) if rule.action == "drop" && rule.state == "enabled" && contains([null, ""], rule.protocol)
        ])
      ]
    ]))
    error_message = "Each Incus guest ACL must drop all non-global IPv6 ranges outside 2000::/3, ULA, link-local, and multicast."
  }

  assert {
    condition = alltrue(flatten([
      for acl in values(incus_network_acl.guest) : [
        for rule in acl.egress : !contains(split(",", rule.destination), "::ffff:0:0/96")
        if rule.state == "enabled"
      ]
    ]))
    error_message = "No enabled Incus guest egress rule may use the IPv4-mapped IPv6 literal that Incus classifies as IPv4."
  }

  assert {
    condition = alltrue(flatten([
      for acl in values(incus_network_acl.guest) : [
        for rule in acl.egress : !anytrue([
          for destination in split(",", rule.destination) : strcontains(destination, "/") && (
            try(cidrcontains(destination, local.network_ipv6), false) ||
            try(cidrcontains(local.network_ipv6, destination), false)
          )
        ]) if rule.action == "drop" && rule.state == "enabled"
      ]
    ]))
    error_message = "No CIDR-based drop may overlap the bridge IPv6 /64; on-bridge drops must leave holes for permitted peers."
  }

  assert {
    condition = alltrue(flatten([
      for acl in values(incus_network_acl.guest) : [
        for prefix in ["fe80::/10", "ff00::/8"] : alltrue([
          for protocol in ["tcp", "udp"] : anytrue([
            for rule in acl.egress : rule.action == "drop" && rule.state == "enabled" &&
            rule.protocol == protocol && contains(split(",", rule.destination), prefix)
          ])
          ]) && !anytrue([
          for rule in acl.egress : anytrue([
            for destination in split(",", rule.destination) : strcontains(destination, "/") && (
              try(cidrcontains(destination, prefix), false) || try(cidrcontains(prefix, destination), false)
            )
          ]) if rule.action == "drop" && rule.state == "enabled" && contains([null, ""], rule.protocol)
        ])
      ]
    ]))
    error_message = "Link-local and multicast IPv6 destinations must have TCP and UDP drops, but no protocol-independent CIDR drop."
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
