resource "incus_profile" "default" {
  name        = "default"
  project     = incus_project.user.name
  description = "Default restricted-user profile"

  config = {
    "boot.autostart"          = "true"
    "security.nesting"        = "false"
    "security.idmap.isolated" = "true"
    "limits.processes"        = "1024"
    "security.syscalls.deny" = join("\n", [
      "perf_event_open errno 1",
      "io_setup errno 1",
      "io_submit errno 1",
      "io_getevents errno 1",
      "io_cancel errno 1",
      "io_destroy errno 1",
      "ptrace errno 1",
    ])
  }

  device {
    name = "root"
    type = "disk"

    properties = {
      pool = incus_storage_pool.default.name
      path = "/"
    }
  }

  device {
    name = "eth0"
    type = "nic"

    properties = merge(local.base_eth0_properties, {
      "security.acls"                       = incus_network_acl.default_deny.name
      "security.acls.default.egress.action" = "drop"
    })
  }
}
