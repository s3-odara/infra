locals {
  repository             = "infra"
  cachix                 = jsondecode(file("${path.module}/../cachix.json"))
  main_only_environments = toset(["cachix", "update"])
}

resource "github_repository" "infra" {
  name                   = local.repository
  visibility             = "public"
  allow_auto_merge       = true
  delete_branch_on_merge = true

  security_and_analysis {
    secret_scanning {
      status = "enabled"
    }
    secret_scanning_push_protection {
      status = "enabled"
    }
    secret_scanning_non_provider_patterns {
      status = "enabled"
    }
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes = [
      allow_merge_commit,
      allow_rebase_merge,
      allow_squash_merge,
      description,
      has_discussions,
      has_issues,
      has_projects,
      has_wiki,
      homepage_url,
      topics,
    ]
  }
}

resource "github_repository_vulnerability_alerts" "infra" {
  repository = github_repository.infra.name
  enabled    = true
}

resource "github_repository_dependabot_security_updates" "infra" {
  repository = github_repository.infra.name
  enabled    = true
}

resource "github_repository_ruleset" "main" {
  name        = "main"
  repository  = github_repository.infra.name
  target      = "branch"
  enforcement = "active"
  depends_on  = [github_repository_ruleset.main_pr_gate]

  conditions {
    ref_name {
      include = ["~DEFAULT_BRANCH"]
      exclude = []
    }
  }

  rules {
    deletion         = true
    non_fast_forward = true

    required_status_checks {
      strict_required_status_checks_policy = false
      do_not_enforce_on_create             = false

      required_check {
        context        = "check"
        integration_id = 15368
      }

      required_check {
        context        = "build closures"
        integration_id = 15368
      }
    }
  }
}

# Only the maintainer can bypass PR requirements; checks remain mandatory.
resource "github_repository_ruleset" "main_pr_gate" {
  name        = "main PR gate"
  repository  = github_repository.infra.name
  target      = "branch"
  enforcement = "active"

  bypass_actors {
    actor_id    = 76041920
    actor_type  = "User"
    bypass_mode = "always"
  }

  conditions {
    ref_name {
      include = ["~DEFAULT_BRANCH"]
      exclude = []
    }
  }

  rules {
    pull_request {
      dismiss_stale_reviews_on_push   = true
      require_code_owner_review       = true
      required_approving_review_count = 1
    }
  }
}

resource "github_repository_environment" "main_only" {
  for_each = local.main_only_environments

  repository  = github_repository.infra.name
  environment = each.value

  deployment_branch_policy {
    protected_branches     = false
    custom_branch_policies = true
  }
}

resource "github_repository_environment_deployment_policy" "main_only" {
  for_each = local.main_only_environments

  repository     = github_repository.infra.name
  environment    = github_repository_environment.main_only[each.key].environment
  branch_pattern = "main"
}

resource "github_actions_repository_permissions" "infra" {
  repository           = github_repository.infra.name
  enabled              = true
  allowed_actions      = "selected"
  sha_pinning_required = true

  allowed_actions_config {
    github_owned_allowed = true
    patterns_allowed     = []
    verified_allowed     = false
  }
}

resource "github_workflow_repository_permissions" "infra" {
  repository                       = github_repository.infra.name
  default_workflow_permissions     = "read"
  can_approve_pull_request_reviews = false
}

resource "github_actions_variable" "update_app_client_id" {
  repository    = github_repository.infra.name
  variable_name = "UPDATE_APP_CLIENT_ID"
  value         = "Iv23liAvhK1jIpXu0kUj"
}

resource "github_actions_variable" "cachix_cache_name" {
  repository    = github_repository.infra.name
  variable_name = "CACHIX_CACHE_NAME"
  value         = local.cachix.cache_name
}

resource "github_actions_variable" "cachix_public_key" {
  repository    = github_repository.infra.name
  variable_name = "CACHIX_PUBLIC_KEY"
  value         = local.cachix.public_key
}
