locals {
  share_modes = {
    noLimit                        = "no limit"
    excludeSharingToSecurityGroups = "exclude sharing with security groups"
  }

  # A region in the settings is a datacenter region, such as europe, or one of these larger areas. Microsoft decides per
  # tenant which of the two is allowed: https://learn.microsoft.com/power-platform/admin/macro-regions
  macro_regions = ["asia-pacific", "emea", "eu-efta", "europe-uk", "north-america", "the-americas"]

  regions = { for name, environment in local.environments : name => try(environment.region, local.tenant.tenant.defaultRegion) }

  # The settings of a group: its profile, with the overrides on top.
  group_profiles = {
    for key, group in local.environment_groups :
    key => merge(local.managed_environment_profiles[group.managedEnvironment.profile], try(group.managedEnvironment.overrides, {}))
  }

  environment_arguments = {
    for name, environment in local.environments : name => {
      display_name         = environment.displayName
      description          = environment.description
      type                 = environment.type
      location             = contains(local.macro_regions, local.regions[name]) ? null : local.regions[name]
      macro_region         = contains(local.macro_regions, local.regions[name]) ? local.regions[name] : null
      environment_group_id = can(environment.environmentGroup) ? powerplatform_environment_group.this[environment.environmentGroup].id : null
      # A developer environment belongs to one person, so it has an owner instead of a security group.
      owner_id = environment.type == "Developer" ? data.azuread_user.owner[name].object_id : null
      dataverse = {
        domain        = environment.domain
        currency_code = try(environment.currency, local.tenant.tenant.defaultCurrency)
        language_code = try(environment.language, local.tenant.tenant.defaultLanguage)
        # All zeros means that no security group limits who can open the environment.
        security_group_id = environment.type == "Developer" ? null : lookup(
          local.security_group_ids,
          try(environment.securityGroup, "00000000-0000-0000-0000-000000000000"),
          try(environment.securityGroup, "00000000-0000-0000-0000-000000000000"),
        )
      }
    }
  }

  environment_ids = {
    for name, environment in merge(powerplatform_environment.nonproduction, powerplatform_environment.production) :
    name => environment.id
  }
}

resource "powerplatform_environment_group" "this" {
  for_each = local.environment_groups

  display_name = each.value.displayName
  description  = each.value.description
}

# An environment in a group takes its Managed Environment settings from the group. That is why there is
# no powerplatform_managed_environment here: the provider ignores it for environments in a group.
resource "powerplatform_environment_group_rule_set" "this" {
  for_each = local.environment_groups

  environment_group_id = powerplatform_environment_group.this[each.key].id

  rules = {
    sharing_controls = {
      share_mode      = local.share_modes[local.group_profiles[each.key].limitSharingMode]
      share_max_limit = local.group_profiles[each.key].maxLimitUserSharing
    }
    solution_checker_enforcement = {
      solution_checker_mode = local.group_profiles[each.key].solutionCheckerMode
      # Despite its name, true means: only send an email when a solution is blocked.
      send_emails_enabled = local.group_profiles[each.key].suppressValidationEmails
    }
    usage_insights = {
      insights_enabled = local.group_profiles[each.key].includeInsights
    }
    maker_welcome_content = {
      maker_onboarding_url      = local.group_profiles[each.key].makerOnboardingUrl
      maker_onboarding_markdown = local.group_profiles[each.key].makerOnboardingMarkdown
    }
    backup_retention = can(each.value.backupRetentionDays) ? { period_in_days = each.value.backupRetentionDays } : null

    advanced_connector_policies = can(local.advanced_connector_policies[each.key]) ? {
      allowed_connectors = [
        for allowed in local.advanced_connector_policies[each.key].allowedConnectors : {
          connector_id    = allowed.connector
          actions_mode    = can(allowed.actions) ? "some_allowed" : "all_allowed"
          allowed_actions = try(allowed.actions, null)
        }
      ]
    } : null
    advanced_connector_policies_only = can(local.advanced_connector_policies[each.key]) ? {
      enabled = local.advanced_connector_policies[each.key].enforceAdvancedConnectorPoliciesOnly
    } : null
  }
}

data "azuread_user" "owner" {
  for_each = { for name, environment in local.environments : name => environment.lifecycle.owner if environment.type == "Developer" }

  user_principal_name = each.value
}

resource "powerplatform_environment" "nonproduction" {
  for_each = { for name, environment in local.environment_arguments : name => environment if environment.type != "Production" }

  display_name         = each.value.display_name
  description          = each.value.description
  environment_type     = each.value.type
  location             = each.value.location
  macro_region         = each.value.macro_region
  environment_group_id = each.value.environment_group_id
  owner_id             = each.value.owner_id
  dataverse            = each.value.dataverse
}

# The same as nonproduction, except that Terraform refuses to delete it. prevent_destroy cannot depend
# on a setting, which is why this is a separate resource.
resource "powerplatform_environment" "production" {
  for_each = { for name, environment in local.environment_arguments : name => environment if environment.type == "Production" }

  display_name         = each.value.display_name
  description          = each.value.description
  environment_type     = each.value.type
  location             = each.value.location
  macro_region         = each.value.macro_region
  environment_group_id = each.value.environment_group_id
  dataverse            = each.value.dataverse

  lifecycle {
    prevent_destroy = true
  }
}

# An environment file with environmentId describes an environment that already exists in the tenant.
import {
  for_each = { for name, environment in local.environments : name => environment.environmentId if can(environment.environmentId) && environment.type != "Production" }
  to       = powerplatform_environment.nonproduction[each.key]
  id       = each.value
}

import {
  for_each = { for name, environment in local.environments : name => environment.environmentId if can(environment.environmentId) && environment.type == "Production" }
  to       = powerplatform_environment.production[each.key]
  id       = each.value
}

data "azuread_client_config" "current" {}

# Gives the pipeline identity access to the Dataverse of an existing environment. It already has that
# access in an environment that it created itself.
resource "powerplatform_environment_application_admin" "pipeline" {
  for_each = { for name, environment in local.environments : name => environment if can(environment.environmentId) }

  environment_id = local.environment_ids[each.key]
  application_id = data.azuread_client_config.current.client_id
}

resource "powerplatform_environment_settings" "this" {
  for_each = { for name, environment in local.environments : name => environment.organizationSettings if can(environment.organizationSettings) }

  environment_id = local.environment_ids[each.key]

  audit_and_logs = {
    audit_settings = {
      is_audit_enabled             = try(each.value.isauditenabled, null)
      is_user_access_audit_enabled = try(each.value.isuseraccessauditenabled, null)
      is_read_audit_enabled        = try(each.value.isreadauditenabled, null)
      log_retention_period_in_days = try(each.value.auditretentionperiodv2, null)
    }
  }

  depends_on = [powerplatform_environment_application_admin.pipeline]
}
