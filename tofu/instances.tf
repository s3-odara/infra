resource "incus_instance" "guest" {
  for_each = local.guests

  name    = each.key
  project = incus_project.user.name
  type    = "container"
  image   = each.value.image

  lifecycle {
    precondition {
      condition     = each.value.host_id >= 2 && each.value.host_id <= 254
      error_message = "${each.key}.host_id must be a usable host address (2..254) inside network_ipv4."
    }
  }

  profiles = [
    incus_profile.default.name
  ]

  config = {
    "limits.cpu.allowance" = each.value.cpu_allowance
    "limits.memory"        = each.value.memory
  }

  device {
    name = "root"
    type = "disk"

    properties = {
      pool = incus_storage_pool.default.name
      path = "/"
      size = each.value.disk_size
    }
  }

  device {
    name = "eth0"
    type = "nic"

    properties = merge(local.base_eth0_properties, {
      "ipv4.address"                        = each.value.ipv4
      "ipv6.address"                        = each.value.ipv6
      "security.acls"                       = incus_network_acl.guest[each.key].name
      "security.acls.default.egress.action" = "allow"
    })
  }
}
