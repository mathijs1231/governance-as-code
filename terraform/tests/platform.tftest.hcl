# Runs offline: both providers are simulated, so nothing is sent to a tenant.
# The provider checks IDs even then, which is why the simulated ones look real.
mock_provider "powerplatform" {
  mock_resource "powerplatform_environment" {
    defaults = { id = "99999999-0000-0000-0000-000000000010" }
  }
  mock_resource "powerplatform_environment_group" {
    defaults = { id = "99999999-0000-0000-0000-000000000011" }
  }
  mock_resource "powerplatform_data_record" {
    defaults = { id = "99999999-0000-0000-0000-000000000012" }
  }
  mock_resource "powerplatform_application_user" {
    defaults = { system_user_id = "99999999-0000-0000-0000-000000000013" }
  }
  mock_data "powerplatform_rest_query" {
    defaults = {
      output = {
        body = <<-JSON
          [
            { "id": "/providers/Microsoft.PowerApps/apis/shared_teams", "metadata": { "unblockable": true } },
            { "id": "/providers/Microsoft.PowerApps/apis/shared_yammer", "metadata": { "unblockable": true } },
            { "id": "/providers/Microsoft.PowerApps/apis/shared_dropbox", "metadata": { "unblockable": false } }
          ]
        JSON
      }
    }
  }
}

mock_provider "azuread" {
  mock_resource "azuread_group" {
    defaults = { object_id = "99999999-0000-0000-0000-000000000001" }
  }
  mock_data "azuread_user" {
    defaults = { object_id = "99999999-0000-0000-0000-000000000002", display_name = "Jane Doe" }
  }
  mock_data "azuread_client_config" {
    defaults = { client_id = "99999999-0000-0000-0000-000000000003" }
  }
}

run "client_template" {
  command = apply

  variables {
    configuration_root = "../client-template"
  }

  assert {
    condition     = keys(powerplatform_environment.nonproduction) == ["dev"] && length(powerplatform_environment.production) == 0
    error_message = "The template must create exactly one sandbox, named dev."
  }

  assert {
    condition = (
      length(powerplatform_tenant_settings.this) == 0 &&
      length(powerplatform_environment_group.this) == 0 &&
      length(azuread_group.this) == 0 &&
      alltrue([for policy in powerplatform_data_loss_prevention_policy.this : policy.environment_type == "OnlyEnvironments"])
    )
    error_message = "The template must not change anything outside its own sandbox."
  }

  assert {
    condition     = length(powerplatform_data_loss_prevention_policy.this["sandbox-baseline"].non_business_connectors) == 0 && length(data.powerplatform_rest_query.unblockable_connectors) == 0
    error_message = "A policy that does not block everything else must only have the connectors that it lists."
  }

  assert {
    condition = alltrue([for id in ["Http", "/providers/Microsoft.PowerApps/apis/shared_gmail"] :
      contains([for connector in powerplatform_data_loss_prevention_policy.this["sandbox-baseline"].blocked_connectors : connector.id], id)
    ])
    error_message = "The HTTP connectors have an id without a path, and all others have one."
  }

  assert {
    condition     = powerplatform_data_loss_prevention_policy.this["sandbox-baseline"].environments == toset([powerplatform_environment.nonproduction["dev"].id])
    error_message = "The policy must apply to the dev environment and nothing else."
  }
}

run "complete_example" {
  command = apply

  # Its own state, so this run does not depend on the one above.
  state_key = "complete_example"

  variables {
    configuration_root = "../examples/contoso"
  }

  assert {
    condition     = keys(powerplatform_environment.nonproduction) == ["acc", "dev", "sbx-jdoe", "test"] && keys(powerplatform_environment.production) == ["prod"]
    error_message = "Production environments must use the resource that cannot be deleted, and sandboxes must be included."
  }

  assert {
    condition = (
      powerplatform_environment.nonproduction["dev"].location == "europe" &&
      powerplatform_environment.nonproduction["dev"].dataverse.currency_code == "EUR" &&
      powerplatform_environment.nonproduction["dev"].dataverse.language_code == 1033
    )
    error_message = "An environment must take region, currency and language from _tenant.yaml."
  }

  assert {
    condition = (
      powerplatform_environment.nonproduction["dev"].dataverse.security_group_id == azuread_group.this["pp-agents-dev"].object_id &&
      powerplatform_environment.nonproduction["dev"].owner_id == null
    )
    error_message = "@group: must become the object ID of the Entra group."
  }

  assert {
    condition     = powerplatform_environment.nonproduction["sbx-jdoe"].owner_id == data.azuread_user.owner["sbx-jdoe"].object_id
    error_message = "A developer environment must belong to lifecycle.owner."
  }

  assert {
    condition     = powerplatform_environment.nonproduction["acc"].environment_group_id == powerplatform_environment_group.this["agents-acc"].id
    error_message = "An environment must join its environment group."
  }

  assert {
    condition     = !contains(keys(azuread_group.this), "pp-platform-admins") && length(azuread_group.this) == 5
    error_message = "A group with mode reference must not be created."
  }

  assert {
    condition = (
      powerplatform_environment_group_rule_set.this["agents-acc"].rules.solution_checker_enforcement.solution_checker_mode == "warn" &&
      powerplatform_environment_group_rule_set.this["agents-prod"].rules.solution_checker_enforcement.solution_checker_mode == "block" &&
      powerplatform_environment_group_rule_set.this["agents-acc"].rules.sharing_controls.share_max_limit == 0 &&
      powerplatform_environment_group_rule_set.this["agents-acc"].rules.backup_retention.period_in_days == 14 &&
      powerplatform_environment_group_rule_set.this["agents-nonprod"].rules.backup_retention == null
    )
    error_message = "A group must use its profile, with the overrides on top."
  }

  assert {
    condition = (
      powerplatform_environment_group_rule_set.this["agents-nonprod"].rules.advanced_connector_policies == null &&
      powerplatform_environment_group_rule_set.this["agents-prod"].rules.advanced_connector_policies_only.enabled == false &&
      { for allowed in powerplatform_environment_group_rule_set.this["agents-prod"].rules.advanced_connector_policies.allowed_connectors : allowed.connector_id => allowed.actions_mode if contains(["shared_teams", "shared_sharepointonline"], allowed.connector_id) } ==
      { shared_teams = "all_allowed", shared_sharepointonline = "some_allowed" }
    )
    error_message = "The advanced connector policy must reach its own group only."
  }

  assert {
    condition = (
      powerplatform_tenant_settings.this["tenant"].disable_nps_comments_reachout &&
      powerplatform_tenant_settings.this["tenant"].power_platform.power_apps.disable_share_with_everyone &&
      powerplatform_tenant_settings.this["tenant"].power_platform.environments.disable_preferred_data_location_for_teams_environment == false &&
      powerplatform_tenant_settings.this["tenant"].power_platform.governance.disable_developer_environment_creation_by_non_admin_users &&
      powerplatform_tenant_settings.this["tenant"].power_platform.teams_integration.share_with_colleagues_user_limit == 10000 &&
      powerplatform_tenant_settings.this["tenant"].power_platform.power_automate == null
    )
    error_message = "Tenant settings must reach the provider under its own names, and settings that are not listed must stay unmanaged."
  }

  assert {
    condition     = powerplatform_environment_settings.this["prod"].audit_and_logs.audit_settings.log_retention_period_in_days == 365
    error_message = "Audit settings must reach the environment."
  }

  assert {
    condition = (
      powerplatform_data_record.team["dev/pp-agents-dev"].columns.membershiptype == 1 &&
      powerplatform_security_role_assignment.team["dev/pp-agents-dev/Bot Transcript Viewer"].team_id == powerplatform_data_record.team["dev/pp-agents-dev"].id &&
      length(powerplatform_security_role_assignment.team) == 9
    )
    error_message = "Every role of a group must be assigned to its team."
  }

  assert {
    condition = (
      length(powerplatform_application_user.this) == 8 &&
      powerplatform_security_role_assignment.application_user["prod/gac-reader/Basic User"].system_user_id == powerplatform_application_user.this["prod/gac-reader"].system_user_id
    )
    error_message = "Every application user must exist in each of its environments, with its roles."
  }

  assert {
    condition = (
      powerplatform_data_loss_prevention_policy.this["tenant-baseline"].environment_type == "AllEnvironments" &&
      length(powerplatform_data_loss_prevention_policy.this["tenant-baseline"].environments) == 0 &&
      powerplatform_data_loss_prevention_policy.this["tenant-baseline"].default_connectors_classification == "Blocked" &&
      length(powerplatform_data_loss_prevention_policy.this["tenant-baseline"].business_connectors) == 14
    )
    error_message = "The baseline must cover the tenant and contain the connectors of both sets."
  }

  assert {
    condition = (
      toset([for connector in powerplatform_data_loss_prevention_policy.this["tenant-baseline"].non_business_connectors : basename(connector.id)]) ==
      toset(["shared_msnweather", "shared_rss", "shared_yammer"])
    )
    error_message = "A policy that blocks everything else must have the connectors that cannot be blocked in nonBusiness, unless it lists them."
  }

  assert {
    condition     = local.policy_environments["agents-nonprod"] == toset(["acc", "dev", "sbx-jdoe", "test"]) && local.policy_environments["agents-prod"] == toset(["prod"])
    error_message = "A policy for an environment group must apply to every environment in that group."
  }

  assert {
    condition = {
      for connector in powerplatform_data_loss_prevention_policy.this["agents-nonprod"].business_connectors :
      connector.id => [for rule in connector.endpoint_rules : "${rule.order} ${rule.behavior} ${rule.endpoint}"]
      if length(connector.endpoint_rules) > 0
    } == { "/providers/Microsoft.PowerApps/apis/shared_webcontents" = ["1 Allow https://*.contoso.com", "2 Deny *"] }
    error_message = "Endpoint rules must keep their order and belong to one connector."
  }

  assert {
    condition = {
      for connector in powerplatform_data_loss_prevention_policy.this["agents-nonprod"].business_connectors :
      connector.id => concat([connector.default_action_rule_behavior], [for rule in connector.action_rules : "${rule.behavior} ${rule.action_id}"])
      if connector.default_action_rule_behavior != ""
    } == { "/providers/Microsoft.PowerApps/apis/shared_sql" = ["Allow", "Block DeleteItem_V2", "Block ExecutePassThroughNativeQuery_V2"] }
    error_message = "Action rules must belong to one connector."
  }

  assert {
    condition = {
      for pattern in powerplatform_data_loss_prevention_policy.this["agents-prod"].custom_connectors_patterns :
      pattern.order => "${pattern.data_group} ${pattern.host_url_pattern}"
    } == { 1 = "Business https://ticketing.contoso.com/*", 2 = "Blocked *" }
    error_message = "Custom connector patterns must keep the order of the file."
  }
}

run "special_cases" {
  command = plan

  state_key = "special_cases"

  variables {
    configuration_root = "./tests/special-cases"
  }

  # Terraform cannot import from a simulated provider without this.
  override_resource {
    target = powerplatform_environment.nonproduction["existing"]
    values = { id = "aaaaaaaa-0000-0000-0000-000000000001" }
  }

  assert {
    condition = (
      powerplatform_environment.production["prod"].macro_region == "north-america" &&
      powerplatform_environment.production["prod"].dataverse.currency_code == "USD"
    )
    error_message = "A value in an environment file must win over the default in _tenant.yaml."
  }

  assert {
    condition     = powerplatform_environment.nonproduction["existing"].location == "europe"
    error_message = "A datacenter region and a macro region must reach the provider under their own names."
  }

  assert {
    condition     = powerplatform_environment.production["prod"].dataverse.security_group_id == "00000000-0000-0000-0000-000000000000"
    error_message = "Without securityGroup, an environment must get the all-zero ID."
  }

  assert {
    condition = (
      keys(powerplatform_environment_application_admin.pipeline) == ["existing"] &&
      powerplatform_environment_application_admin.pipeline["existing"].application_id == "99999999-0000-0000-0000-000000000003"
    )
    error_message = "The pipeline identity must get access to an existing environment, and only there."
  }

  assert {
    condition = (
      toset([for connector in powerplatform_data_loss_prevention_policy.this["all-but-prod"].business_connectors : basename(connector.id)]) == toset(["shared_teams", "shared_sql", "shared_dropbox"]) &&
      toset([for connector in powerplatform_data_loss_prevention_policy.this["all-but-prod"].blocked_connectors : basename(connector.id)]) == toset(["shared_box"])
    )
    error_message = "An active exception must move its connector, and an expired one must not."
  }

  assert {
    condition     = powerplatform_environment.nonproduction["developer"].display_name == "Contoso Developer Jane Doe"
    error_message = "The name of a developer environment must get the name of its owner in Entra."
  }

  assert {
    condition     = keys(powerplatform_environment_group.this) == ["folder", "locked", "one-file"]
    error_message = "A list must be read from its file and from the folder with the same name."
  }

  assert {
    condition = (
      powerplatform_environment_group_rule_set.this["one-file"].rules.sharing_controls.share_max_limit == null &&
      powerplatform_environment_group_rule_set.this["one-file"].rules.ai_generated_descriptions.ai_description_enabled == false &&
      powerplatform_environment_group_rule_set.this["one-file"].rules.ai_generative_settings == { bing_search_enabled = false, move_data_across_regions_enabled = true } &&
      powerplatform_environment_group_rule_set.this["folder"].rules.sharing_controls.share_max_limit == 20 &&
      powerplatform_environment_group_rule_set.this["folder"].rules.ai_generated_descriptions == null &&
      powerplatform_environment_group_rule_set.this["folder"].rules.ai_generative_settings == null &&
      powerplatform_environment_group_rule_set.this["folder"].rules.content_security_policy == null
    )
    error_message = "A rule must reach its own group, and a rule that is not in the file must stay out."
  }

  assert {
    condition = (
      powerplatform_environment_group_rule_set.this["one-file"].rules.content_security_policy.enabled &&
      !powerplatform_environment_group_rule_set.this["one-file"].rules.content_security_policy.enabled_for_canvas &&
      powerplatform_environment_group_rule_set.this["one-file"].rules.content_security_policy.enabled_for_code_apps &&
      powerplatform_environment_group_rule_set.this["one-file"].rules.content_security_policy.configuration.strict_csp &&
      powerplatform_environment_group_rule_set.this["one-file"].rules.content_security_policy.configuration.frame_ancestor == tolist(["https://teams.microsoft.com"]) &&
      powerplatform_environment_group_rule_set.this["one-file"].rules.content_security_policy.configuration_for_canvas == null &&
      powerplatform_environment_group_rule_set.this["one-file"].rules.content_security_policy.report_uri == "https://contoso.com/csp"
    )
    error_message = "The content security policy must keep the kinds of apps apart."
  }

  assert {
    condition = (
      powerplatform_environment.production["prod"].cadence == "Frequent" &&
      powerplatform_environment.production["prod"].allow_moving_data_across_regions &&
      powerplatform_environment.production["prod"].allow_microsoft_365_services
    )
    error_message = "The update cadence and generative AI settings must reach the environment."
  }

  assert {
    condition = (
      local.environment_arguments["flex-routing"].allow_flex_routing == null &&
      local.environment_arguments["flex-routing"].allow_microsoft_365_services == null
    )
    error_message = "Generative AI settings must stay out when the environment group has generativeAi."
  }

  assert {
    condition = (
      powerplatform_environment_settings.this["prod"].audit_and_logs.plugin_trace_log_setting == "Exception" &&
      powerplatform_environment_settings.this["prod"].email.email_settings.max_upload_file_size_in_bytes == 32768000 &&
      powerplatform_environment_settings.this["prod"].privacy_and_security.blocked_attachment_extensions == toset(["exe", "dll", "ps1"])
    )
    error_message = "The values of Dataverse must become the values of the provider."
  }

  assert {
    condition = (
      powerplatform_environment_settings.this["prod"].product.features.enable_ai_prompts == false &&
      powerplatform_environment_settings.this["prod"].product.features.enable_transcript_recording_for_copilot_studio == false &&
      powerplatform_environment_settings.this["prod"].product.features.enable_copilot_answer_control == false &&
      powerplatform_environment_settings.this["prod"].product.features.enable_ai_powered_chat == "Off" &&
      powerplatform_environment_settings.this["prod"].product.features.natural_language_grid_and_view_search == "AllUsers" &&
      powerplatform_environment_settings.this["prod"].product.features.allow_ai_to_generate_charts == "Auto"
    )
    error_message = "Each choice for a feature must keep its meaning."
  }

  assert {
    condition = (
      powerplatform_environment_settings.this["prod"].product.security.enable_ip_based_firewall_rule_in_audit_mode &&
      powerplatform_environment_settings.this["prod"].product.security.allowed_ip_range_for_firewall == toset(["192.0.2.0/24", "198.51.100.0/24"])
    )
    error_message = "The firewall settings must reach the environment."
  }

  assert {
    condition = (
      local.sent_setting_blocks["prod"] == ["features", "security"] &&
      length(local.sent_setting_blocks["existing"]) == 0 &&
      powerplatform_environment_settings.this["existing"].audit_and_logs.audit_settings.is_audit_enabled
    )
    error_message = "Features and security settings must stay out when the file does not use them."
  }

  assert {
    condition = (
      length(local.sent_setting_blocks["locked"]) == 0 &&
      powerplatform_environment_settings.this["locked"].email.email_settings.max_upload_file_size_in_bytes == 32768000
    )
    error_message = "Settings that go together with one that a rule of the group locks must stay out, because the service refuses them."
  }
}
