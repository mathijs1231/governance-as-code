locals {
  # The policy API uses its own names for the data groups.
  default_groups = {
    business    = "Confidential"
    nonBusiness = "General"
    blocked     = "Blocked"
  }
  pattern_groups = {
    business    = "Business"
    nonBusiness = "NonBusiness"
    blocked     = "Blocked"
    ignore      = "Ignore"
  }

  # Environments in the scope of a policy: the ones it names, and every environment in the groups it names.
  policy_environments = {
    for key, policy in local.dlp_policies : key => setunion(
      try(policy.scope.environments, []),
      [for name, environment in local.environments : name if contains(try(policy.scope.environmentGroups, []), try(environment.environmentGroup, ""))],
    )
  }

  # Connector names per policy and data group, with "@set:" references filled in.
  listed_connectors = {
    for name, policy in local.dlp_policies : name => {
      for group in ["business", "nonBusiness", "blocked"] :
      group => toset(flatten([
        for item in try(policy.connectorGroups[group], []) : lookup(local.connector_groups, item, tolist([item]))
      ]))
    }
  }

  # An active exception moves one connector to another data group of the policy.
  classified_connectors = {
    for name, groups in local.listed_connectors : name => {
      for group, connectors in groups :
      group => setunion(
        setsubtract(connectors, [for exception in local.active_dlp_exceptions : exception.connector if exception.policy == name]),
        [for exception in local.active_dlp_exceptions : exception.connector if exception.policy == name && exception.classification == group],
      )
    }
  }

  # The connectors as the provider expects them, with their action and endpoint rules.
  connectors = {
    for name, groups in local.classified_connectors : name => {
      for group, connectors in groups : group => [
        for connector in connectors : {
          # The HTTP connectors are built in, and have an id without a path.
          id                           = startswith(connector, "shared_") ? "/providers/Microsoft.PowerApps/apis/${connector}" : connector
          default_action_rule_behavior = try(local.dlp_policies[name].connectorRules[connector].actions.default, "")
          action_rules = concat(
            [for action in try(local.dlp_policies[name].connectorRules[connector].actions.deny, []) : { action_id = action, behavior = "Block" }],
            [for action in try(local.dlp_policies[name].connectorRules[connector].actions.allow, []) : { action_id = action, behavior = "Allow" }],
          )
          endpoint_rules = [
            for index, rule in try(local.dlp_policies[name].connectorRules[connector].endpointRules, []) :
            { order = index + 1, endpoint = rule.endpoint, behavior = rule.behavior }
          ]
        }
      ]
    }
  }
}

resource "powerplatform_data_loss_prevention_policy" "this" {
  for_each = local.dlp_policies

  display_name                      = each.value.name
  default_connectors_classification = local.default_groups[each.value.defaultClassification]
  environment_type                  = each.value.scope.type
  environments                      = [for name in local.policy_environments[each.key] : local.environment_ids[name]]

  business_connectors     = local.connectors[each.key].business
  non_business_connectors = local.connectors[each.key].nonBusiness
  blocked_connectors      = local.connectors[each.key].blocked

  custom_connectors_patterns = [
    for index, rule in each.value.customConnectorPatterns : {
      order            = index + 1
      host_url_pattern = rule.pattern
      data_group       = local.pattern_groups[rule.classification]
    }
  ]
}
