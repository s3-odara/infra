locals {
  # Any guest listed as a source in another guest's private_ports is allowed
  # to initiate egress to that destination automatically. allowed_egress_peers
  # in topology.json only needs to list non-private_ports internal targets
  # (e.g. knot DNS on public_ports or public-HTTPS hairpin targets).
  inferred_egress_peers = {
    for name in keys(local.guests) : name => distinct([
      for target_name, target in local.guests : target_name
      if anytrue([for port in target.private_ports : port.source == name])
    ])
  }

  # Incus evaluates network ACL rules by action precedence (drop > reject > allow),
  # so a broad drop cannot be overridden by a narrower allow in the same ACL.
  # Both bridge prefixes use the same allowed host IDs: the gateway (ID 1)
  # plus inferred and declared egress peers.
  guest_allowed_bridge_ids = {
    for name, guest in local.guests : name => [
      for s in sort(distinct([
        for id in concat(
          [1],
          [
            for peer in concat(guest.allowed_egress_peers, local.inferred_egress_peers[name]) :
            local.guests[peer].host_id if contains(keys(local.guests), peer)
          ],
        ) : format("%03d", id)
      ])) : tonumber(s)
    ]
  }

  # Compute the gaps once for both bridge prefixes. The end of -1 means
  # the last address of whichever prefix is rendered.
  guest_bridge_denied_intervals = {
    for name, allowed_ids in local.guest_allowed_bridge_ids : name => [
      for idx, last in concat([for id in allowed_ids : id - 1], [-1]) : {
        first = idx == 0 ? 0 : allowed_ids[idx - 1] + 1
        last  = last
      } if last == -1 || (idx == 0 ? 0 : allowed_ids[idx - 1] + 1) <= last
    ]
  }

  guest_bridge_denied_egress = {
    for name, intervals in local.guest_bridge_denied_intervals : name => {
      for family, network in { ipv4 = local.network_ipv4, ipv6 = local.network_ipv6 } : family => [
        for interval in intervals : join("-", distinct([
          cidrhost(network, interval.first),
          cidrhost(network, interval.last),
        ]))
      ]
    }
  }

  # Exclude the local /64 from fc00::/7 by taking the opposite child at
  # each prefix bit.
  other_ula = [
    for length in range(7, 64) : cidrsubnet(
      "${cidrhost(local.network_ipv6, 1)}/${length}", 1,
      cidrcontains(cidrsubnet("${cidrhost(local.network_ipv6, 1)}/${length}", 1, 0), cidrhost(local.network_ipv6, 1)) ? 1 : 0
    )
  ]
  # Complement of 2000::/3 (global unicast), fc00::/7 (ULA),
  # fe80::/10 (link-local), and ff00::/8 (multicast).
  non_global_ipv6 = [
    "0000::/3",
    "4000::/2",
    "8000::/2",
    "c000::/3",
    "e000::/4",
    "f000::/5",
    "f800::/6",
    "fe00::/9",
    "fec0::/10",
  ]
  non_public_ipv6 = concat(
    local.non_global_ipv6,
    [
      for prefix in jsondecode(file("${path.module}/../non-public-ipv6.json")) : prefix
      if try(cidrcontains("2000::/3", prefix), false)
    ],
  )
  non_public_ipv4   = jsondecode(file("${path.module}/../non-public-ipv4.json"))
  bridge_octets     = [for o in split(".", split("/", local.network_ipv4)[0]) : tonumber(o)]
  bridge_subnet_idx = local.bridge_octets[1] * 256 + local.bridge_octets[2]
  rfc10_denied_ranges = concat(
    local.bridge_subnet_idx > 0 ? [
      "10.0.0.0-10.${floor((local.bridge_subnet_idx - 1) / 256)}.${(local.bridge_subnet_idx - 1) % 256}.255"
    ] : [],
    local.bridge_subnet_idx < 65535 ? [
      "10.${floor((local.bridge_subnet_idx + 1) / 256)}.${(local.bridge_subnet_idx + 1) % 256}.0-10.255.255.255"
    ] : [],
  )

  common_denied_egress = concat(
    local.rfc10_denied_ranges,
    [
      for cidr in local.non_public_ipv4 : cidr
      if !contains(["10.0.0.0/8", "127.0.0.0/8"], cidr)
    ],
  )
}

resource "incus_network_acl" "default_deny" {
  project     = incus_project.user.name
  name        = "default-deny"
  description = "Fail-closed fallback ACL for unmanaged containers using the default profile"
}

resource "incus_network_acl" "guest" {
  for_each = local.guests

  project = incus_project.user.name
  name    = each.key

  lifecycle {
    precondition {
      condition     = local.bridge_octets[0] == 10 && cidrnetmask(local.network_ipv4) == "255.255.255.0"
      error_message = "Bridge complement calculations require network_ipv4 to be a /24 inside 10.0.0.0/8."
    }

    precondition {
      condition = alltrue([
        for peer in each.value.allowed_egress_peers : contains(keys(local.all_guests), peer)
      ])
      error_message = "${each.key}.allowed_egress_peers contains an unknown guest name."
    }
  }

  # Provider reads an empty rule set back as null.
  ingress = length(each.value.public_ports) + length(each.value.private_ports) > 0 ? concat(
    [
      for port in each.value.public_ports : {
        action           = "allow"
        protocol         = port.protocol
        destination_port = tostring(port.port)
        state            = "enabled"
      }
    ],
    [
      for port in each.value.private_ports : {
        action   = "allow"
        protocol = port.protocol
        source = contains(keys(local.all_guests), port.source) ? join(",", [
          "${local.all_guests[port.source].ipv4}/32",
          "${local.all_guests[port.source].ipv6}/128",
        ]) : port.source
        destination_port = tostring(port.port)
        state            = "enabled"
      }
    ],
  ) : null

  # Bridge ACL egress cannot use nftables reject.
  # Block non-public ranges outside the bridge and unauthorized bridge peers.
  egress = concat(
    [
      for destination in distinct(concat(
        local.common_denied_egress,
        local.guest_bridge_denied_egress[each.key].ipv4,
        local.non_public_ipv6,
        [
          join(",", local.other_ula),
          join(",", local.guest_bridge_denied_egress[each.key].ipv6),
        ],
        )) : {
        action      = "drop"
        destination = destination
        state       = "enabled"
      }
    ],
    # Don't allow transport traffic to bypass peer isolation via link-local
    # or multicast destinations. Leave ICMPv6 control traffic (NDP/MLD) alone.
    [
      for protocol in ["tcp", "udp"] : {
        action      = "drop"
        protocol    = protocol
        destination = "fe80::/10,ff00::/8"
        state       = "enabled"
      }
    ],
  )
}
