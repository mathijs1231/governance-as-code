locals {
  tenant = yamldecode(file("${var.configuration_root}/environments/_tenant.yaml"))

  environments = {
    for file in fileset("${var.configuration_root}/environments", "*.yaml") :
    trimsuffix(file, ".yaml") => merge(
      local.tenant.defaults,
      yamldecode(file("${var.configuration_root}/environments/${file}"))
    )
    if file != "_tenant.yaml"
  }

  dlp_policies = {
    for file in fileset("${var.configuration_root}/dlp", "*.yaml") :
    trimsuffix(file, ".yaml") => yamldecode(file("${var.configuration_root}/dlp/${file}"))
  }

  environment_ids = {
    for name, environment in merge(powerplatform_environment.sandbox, powerplatform_environment.production) :
    name => environment.id
  }

  # The policy API uses its own names for the data groups.
  default_groups = {
    Business    = "Confidential"
    NonBusiness = "General"
    Blocked     = "Blocked"
  }
}

resource "powerplatform_environment" "sandbox" {
  for_each = { for name, environment in local.environments : name => environment if environment.type == "Sandbox" }

  display_name     = each.value.displayName
  description      = each.value.description
  environment_type = each.value.type
  location         = each.value.location

  dataverse = {
    domain            = each.value.domain
    currency_code     = each.value.currency
    language_code     = each.value.language
    security_group_id = each.value.securityGroupId
  }
}

# The same as sandbox, except that Terraform refuses to delete it. prevent_destroy cannot depend on a
# setting, which is why this is a separate resource.
resource "powerplatform_environment" "production" {
  for_each = { for name, environment in local.environments : name => environment if environment.type == "Production" }

  display_name     = each.value.displayName
  description      = each.value.description
  environment_type = each.value.type
  location         = each.value.location

  dataverse = {
    domain            = each.value.domain
    currency_code     = each.value.currency
    language_code     = each.value.language
    security_group_id = each.value.securityGroupId
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "powerplatform_data_loss_prevention_policy" "this" {
  for_each = local.dlp_policies

  display_name                      = each.value.displayName
  default_connectors_classification = local.default_groups[each.value.defaultGroup]
  environment_type                  = "OnlyEnvironments"
  environments                      = [for name in each.value.environments : local.environment_ids[name]]

  business_connectors = [
    for connector in each.value.connectors.business : {
      id                           = "/providers/Microsoft.PowerApps/apis/${connector}"
      default_action_rule_behavior = ""
      action_rules                 = []
      endpoint_rules               = []
    }
  ]
  non_business_connectors = [
    for connector in each.value.connectors.nonBusiness : {
      id                           = "/providers/Microsoft.PowerApps/apis/${connector}"
      default_action_rule_behavior = ""
      action_rules                 = []
      endpoint_rules               = []
    }
  ]
  blocked_connectors = [
    for connector in each.value.connectors.blocked : {
      id                           = "/providers/Microsoft.PowerApps/apis/${connector}"
      default_action_rule_behavior = ""
      action_rules                 = []
      endpoint_rules               = []
    }
  ]

  custom_connectors_patterns = [
    for index, pattern in each.value.customConnectors : {
      order            = index + 1
      host_url_pattern = pattern.hostUrlPattern
      data_group       = pattern.group
    }
  ]
}
