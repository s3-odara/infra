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
  # Compute the exact complement ranges of allowed bridge host IDs (gateway .1
  # plus inferred and declared egress peers) across the /24 bridge automatically.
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

  guest_bridge_denied_egress = {
    for name, allowed_ids in local.guest_allowed_bridge_ids : name => [
      for idx in range(length(allowed_ids) + 1) : (
        (idx == 0 ? 0 : allowed_ids[idx - 1] + 1) == (idx == length(allowed_ids) ? 255 : allowed_ids[idx] - 1)
        ? cidrhost(local.network_ipv4, idx == 0 ? 0 : allowed_ids[idx - 1] + 1)
        : "${cidrhost(local.network_ipv4, idx == 0 ? 0 : allowed_ids[idx - 1] + 1)}-${cidrhost(local.network_ipv4, idx == length(allowed_ids) ? 255 : allowed_ids[idx] - 1)}"
      )
      if(idx == 0 ? 0 : allowed_ids[idx - 1] + 1) <= (idx == length(allowed_ids) ? 255 : allowed_ids[idx] - 1)
    ]
  }
  # Exclude the local /64 from fc00::/7 by taking the opposite child at
  # each prefix bit. Within the /64, leave only the same peers as on IPv4.
  other_ula = [
    for length in range(7, 64) : cidrsubnet(
      "${cidrhost(local.network_ipv6, 1)}/${length}", 1,
      cidrcontains(cidrsubnet("${cidrhost(local.network_ipv6, 1)}/${length}", 1, 0), cidrhost(local.network_ipv6, 1)) ? 1 : 0
    )
  ]
  guest_bridge_denied_egress_ipv6 = {
    for name, allowed_ids in local.guest_allowed_bridge_ids : name => concat(
      [cidrhost(local.network_ipv6, 0)],
      [
        for idx in range(length(allowed_ids) - 1) : (
          allowed_ids[idx] + 1 == allowed_ids[idx + 1] - 1
          ? cidrhost(local.network_ipv6, allowed_ids[idx] + 1)
          : "${cidrhost(local.network_ipv6, allowed_ids[idx] + 1)}-${cidrhost(local.network_ipv6, allowed_ids[idx + 1] - 1)}"
        )
        if allowed_ids[idx] + 1 < allowed_ids[idx + 1]
      ],
      ["${cidrhost(local.network_ipv6, allowed_ids[length(allowed_ids) - 1] + 1)}-${cidrhost(local.network_ipv6, -1)}"],
    )
  }
  non_public_ipv6   = jsondecode(file("${path.module}/../non-public-ipv6.json"))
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
        local.guest_bridge_denied_egress[each.key],
        local.non_public_ipv6,
        [
          join(",", local.other_ula),
          join(",", local.guest_bridge_denied_egress_ipv6[each.key]),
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
