locals {
  topology = jsondecode(file("${path.module}/../topology.json"))

  archive_buckets = toset([
    for name, guest in local.topology.guests : name
    if try(guest.monthly_archive, false)
  ])

  # R2 Age conditions are expressed in seconds rather than calendar months.
  archive_lock_seconds          = 183 * 24 * 60 * 60
  archive_expiry_seconds        = 184 * 24 * 60 * 60
  abort_multipart_after_seconds = 7 * 24 * 60 * 60
}

# Import existing monthly archive buckets before managing their policies.
import {
  for_each = local.archive_buckets
  to       = cloudflare_r2_bucket.monthly_archives[each.key]
  id       = "${var.account_id}/${each.value}/default"
}

resource "cloudflare_r2_bucket" "monthly_archives" {
  for_each = local.archive_buckets

  account_id = var.account_id
  name       = each.value

  lifecycle {
    prevent_destroy = true
  }
}

resource "cloudflare_r2_managed_domain" "monthly_archives" {
  for_each = local.archive_buckets

  account_id  = var.account_id
  bucket_name = cloudflare_r2_bucket.monthly_archives[each.key].name
  enabled     = false
}

# Each resource below owns the bucket's complete rule set. Add any other lock
# or lifecycle rules here before the first apply; an apply replaces unmanaged
# rules configured in the dashboard.
resource "cloudflare_r2_bucket_lock" "monthly_archives" {
  for_each = local.archive_buckets

  account_id  = var.account_id
  bucket_name = cloudflare_r2_bucket.monthly_archives[each.key].name
  rules = [{
    id      = "retain-monthly-archives-for-six-months"
    enabled = true
    prefix  = "archive/"
    condition = {
      type            = "Age"
      max_age_seconds = local.archive_lock_seconds
    }
  }]
}

resource "cloudflare_r2_bucket_lifecycle" "monthly_archives" {
  for_each = local.archive_buckets

  account_id  = var.account_id
  bucket_name = cloudflare_r2_bucket.monthly_archives[each.key].name
  rules = [
    {
      id      = "expire-unlocked-monthly-archives"
      enabled = true
      conditions = {
        prefix = "archive/"
      }
      delete_objects_transition = {
        condition = {
          type    = "Age"
          max_age = local.archive_expiry_seconds
        }
      }
    },
    {
      id      = "abort-incomplete-multipart-uploads"
      enabled = true
      conditions = {
        prefix = ""
      }
      abort_multipart_uploads_transition = {
        condition = {
          type    = "Age"
          max_age = local.abort_multipart_after_seconds
        }
      }
    },
  ]
}
