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

  # The sources per kind of app. Code apps have no strict mode.
  content_security_policies = {
    for key, group in local.environment_groups : key => {
      for app in ["modelDrivenApps", "canvasApps", "codeApps"] : app => can(group.contentSecurityPolicy[app].sources) ? merge(
        {
          for directive, sources in group.contentSecurityPolicy[app].sources :
          lower(replace(directive, "/([a-z])([A-Z])/", "$${1}_$${2}")) => sources
        },
        app == "codeApps" ? {} : { strict_csp = try(group.contentSecurityPolicy[app].strict, false) },
      ) : null
    }
  }

  # The service refuses all of these settings for an environment whose group has generativeAi, also the ones that the group
  # has no rule for. The group decides then.
  generative_ai = {
    for name, environment in local.environments : name => try(environment.generativeAi, {})
    if !can(local.environment_groups[environment.environmentGroup].generativeAi)
  }

  environment_arguments = {
    for name, environment in local.environments : name => {
      # Every plan looks up the name of the owner, so the environment follows when it changes in Entra.
      display_name         = environment.type == "Developer" ? replace(environment.displayName, "{ownerDisplayName}", data.azuread_user.owner[name].display_name) : environment.displayName
      description          = environment.description
      type                 = environment.type
      location             = contains(local.macro_regions, local.regions[name]) ? null : local.regions[name]
      macro_region         = contains(local.macro_regions, local.regions[name]) ? local.regions[name] : null
      environment_group_id = can(environment.environmentGroup) ? powerplatform_environment_group.this[environment.environmentGroup].id : null
      # A developer environment belongs to one person, so it has an owner instead of a security group.
      owner_id = environment.type == "Developer" ? data.azuread_user.owner[name].object_id : null
      # Without a value in the file, the provider does not change the generative AI settings. The cadence, administration
      # mode and background operations then get its default: Moderate, off and on.
      cadence                          = try(environment.updateCadence, null)
      allow_bing_search                = try(local.generative_ai[name].bingSearch, null)
      allow_flex_routing               = try(local.generative_ai[name].flexRouting, null)
      allow_microsoft_365_services     = try(local.generative_ai[name].microsoft365Services, null)
      allow_moving_data_across_regions = try(local.generative_ai[name].moveDataAcrossRegions, null)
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
        administration_mode_enabled  = try(environment.administrationMode, null)
        background_operation_enabled = try(environment.backgroundOperations, null)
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
      share_mode = local.share_modes[local.group_profiles[each.key].limitSharingMode]
      # The provider wants no number at all when there is no limit.
      share_max_limit = local.group_profiles[each.key].limitSharingMode == "noLimit" ? null : local.group_profiles[each.key].maxLimitUserSharing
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
    ai_generated_descriptions = can(each.value.aiGeneratedDescriptions) ? {
      ai_description_enabled = each.value.aiGeneratedDescriptions
    } : null
    ai_generative_settings = can(each.value.generativeAi) ? {
      bing_search_enabled              = each.value.generativeAi.bingSearch
      move_data_across_regions_enabled = each.value.generativeAi.moveDataAcrossRegions
    } : null
    content_security_policy = can(each.value.contentSecurityPolicy) ? {
      enabled                     = try(each.value.contentSecurityPolicy.modelDrivenApps.enabled, false)
      enabled_for_canvas          = try(each.value.contentSecurityPolicy.canvasApps.enabled, false)
      enabled_for_code_apps       = try(each.value.contentSecurityPolicy.codeApps.enabled, false)
      configuration               = local.content_security_policies[each.key].modelDrivenApps
      configuration_for_canvas    = local.content_security_policies[each.key].canvasApps
      configuration_for_code_apps = local.content_security_policies[each.key].codeApps
      report_uri                  = try(each.value.contentSecurityPolicy.reportUri, null)
      reporting_endpoint          = try(each.value.contentSecurityPolicy.reportingEndpoint, null)
    } : null

    advanced_connector_policies = can(local.advanced_connector_policies[each.key]) ? {
      allowed_connectors = concat(
        [
          for allowed in local.advanced_connector_policies[each.key].allowedConnectors : {
            connector_id    = allowed.connector
            actions_mode    = can(allowed.actions) ? "some_allowed" : "all_allowed"
            allowed_actions = try(allowed.actions, null)
          }
        ],
        [
          for exception in local.active_connector_exceptions : {
            connector_id    = exception.connector
            actions_mode    = "all_allowed"
            allowed_actions = null
          }
          if exception.environmentGroup == each.key && !contains(local.advanced_connector_policies[each.key].allowedConnectors[*].connector, exception.connector)
        ],
      )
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

  cadence                          = each.value.cadence
  allow_bing_search                = each.value.allow_bing_search
  allow_flex_routing               = each.value.allow_flex_routing
  allow_microsoft_365_services     = each.value.allow_microsoft_365_services
  allow_moving_data_across_regions = each.value.allow_moving_data_across_regions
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

  cadence                          = each.value.cadence
  allow_bing_search                = each.value.allow_bing_search
  allow_flex_routing               = each.value.allow_flex_routing
  allow_microsoft_365_services     = each.value.allow_microsoft_365_services
  allow_moving_data_across_regions = each.value.allow_moving_data_across_regions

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

locals {
  organization_settings = {
    for name, environment in local.environments :
    name => { for setting, value in environment.organizationSettings : lower(setting) => value } if can(environment.organizationSettings)
  }
  settings_of_group = {
    for name, environment in local.environments : name => flatten([
      for values in values(try(local.environment_groups[environment.environmentGroup].otherRules, {})) : [for setting in keys(values) : lower(setting)]
    ])
  }

  # The provider sends the settings of each of these lists together. An environment only gets the ones that its file uses.
  # The service refuses all of them when a rule of the group locks one, even when the value is the same. It also refuses
  # the security settings for an environment that is not managed. Invoke-EnvironmentSetting.ps1 sets what is left out.
  setting_blocks = {
    features = [
      "blockaccesstosessiontranscriptsforcopilotstudio", "blocktranscriptrecordingforcopilotstudio",
      "enablecopilotstudiosharedatawithvivainsights", "enablecopilotstudiocrossgeosharedatawithvivainsights",
      "paipreviewscenarioenabled", "aipromptsenabled", "powerappsmakerbotenabled", "iscustomcontrolsincanvasappsenabled",
      "enablecopilotanswercontrol", "appcopilotenabled", "formpredictenabled", "formpredictsmartpasteenabledonbydefault",
      "formfillbaruxenabled", "nlgridsearchsetting", "nlchartdatavisualizationsetting",
    ]
    security = [
      "enableipbasedcookiebinding", "enableipbasedfirewallrule", "enableipbasedfirewallruleinauditmode", "allowapplicationuseraccess",
      "allowmicrosofttrustedservicetags", "allowediprangeforfirewall", "allowedservicetagsforfirewall", "reverseproxyipaddresses",
    ]
  }
  sent_setting_blocks = {
    for name, settings in local.organization_settings : name => [
      for block, names in local.setting_blocks : block
      if length(setintersection(keys(settings), names)) > 0 && length(setintersection(local.settings_of_group[name], names)) == 0
    ]
  }

  # Not known before the environment exists and the pipeline has access, so that Terraform waits with reading its settings.
  readable_environment_ids = {
    for name in keys(local.organization_settings) :
    name => try(powerplatform_environment_application_admin.pipeline[name].id, "") == null ? null : local.environment_ids[name]
  }

  # Dataverse stores these choices as a number, and the provider has a word for each.
  plugin_trace_logs = ["Off", "Exception", "All"]
  on_off_default    = ["Default", "Off", "On"]
  on_off_auto       = ["Off", "Auto", "On"]
  view_search_users = ["UserAsFeatureBecomesAvailable", "NoOne", "AllUsers"]
}

data "powerplatform_environment_settings" "current" {
  for_each = local.organization_settings

  environment_id = local.readable_environment_ids[each.key]
}

# The provider sends its own default for a setting that it does not get. So a setting that is not in the file gets the value
# that the tenant has now. The files use the names and values of Dataverse, which are also what export-settings reads.
locals {
  current_settings = {
    # While Terraform waits, the data has no values. The comparison makes them "known after apply" in the plan. The simulated
    # provider of the tests never has them, which is what every null below is for.
    for name, current in data.powerplatform_environment_settings.current : name => local.readable_environment_ids[name] == null ? null : {
      audit_and_logs       = current.audit_and_logs
      email                = current.email
      privacy_and_security = current.privacy_and_security
      behavior_settings    = try(current.product.behavior_settings, null)
      features             = contains(local.sent_setting_blocks[name], "features") ? try(current.product.features, null) : null
      security             = contains(local.sent_setting_blocks[name], "security") ? try(current.product.security, null) : null
    }
  }
  environment_settings = {
    for name, settings in local.organization_settings : name => {
      audit_and_logs = {
        plugin_trace_log_setting = try(local.plugin_trace_logs[settings.plugintracelogsetting], local.current_settings[name].audit_and_logs.plugin_trace_log_setting, null)
        audit_settings = {
          is_audit_enabled             = try(settings.isauditenabled, local.current_settings[name].audit_and_logs.audit_settings.is_audit_enabled, null)
          is_user_access_audit_enabled = try(settings.isuseraccessauditenabled, local.current_settings[name].audit_and_logs.audit_settings.is_user_access_audit_enabled, null)
          is_read_audit_enabled        = try(settings.isreadauditenabled, local.current_settings[name].audit_and_logs.audit_settings.is_read_audit_enabled, null)
          log_retention_period_in_days = try(settings.auditretentionperiodv2, local.current_settings[name].audit_and_logs.audit_settings.log_retention_period_in_days, null)
        }
      }
      email = {
        email_settings = {
          max_upload_file_size_in_bytes = try(settings.maxuploadfilesize, local.current_settings[name].email.email_settings.max_upload_file_size_in_bytes, null)
        }
      }
      privacy_and_security = {
        blocked_attachment_extensions = try(
          toset(compact([for extension in split(";", settings.blockedattachments) : trimspace(extension)])),
          local.current_settings[name].privacy_and_security.blocked_attachment_extensions,
          null,
        )
      }
      behavior_settings = {
        show_dashboard_cards_in_expanded_state = try(settings.bounddashboarddefaultcardexpanded, local.current_settings[name].behavior_settings.show_dashboard_cards_in_expanded_state, null)
      }
      features = contains(local.sent_setting_blocks[name], "features") ? {
        # Dataverse stores the first two as a block, the provider as a permission.
        enable_access_to_session_transcripts_for_copilot_studio       = try(!settings.blockaccesstosessiontranscriptsforcopilotstudio, local.current_settings[name].features.enable_access_to_session_transcripts_for_copilot_studio, null)
        enable_transcript_recording_for_copilot_studio                = try(!settings.blocktranscriptrecordingforcopilotstudio, local.current_settings[name].features.enable_transcript_recording_for_copilot_studio, null)
        enable_copilot_studio_share_data_with_viva_insights           = try(settings.enablecopilotstudiosharedatawithvivainsights, local.current_settings[name].features.enable_copilot_studio_share_data_with_viva_insights, null)
        enable_copilot_studio_cross_geo_share_data_with_viva_insights = try(settings.enablecopilotstudiocrossgeosharedatawithvivainsights, local.current_settings[name].features.enable_copilot_studio_cross_geo_share_data_with_viva_insights, null)
        enable_preview_and_experimental_ai_models                     = try(settings.paipreviewscenarioenabled, local.current_settings[name].features.enable_preview_and_experimental_ai_models, null)
        enable_ai_prompts                                             = try(settings.aipromptsenabled, local.current_settings[name].features.enable_ai_prompts, null)
        enable_powerapps_maker_bot                                    = try(settings.powerappsmakerbotenabled, local.current_settings[name].features.enable_powerapps_maker_bot, null)
        power_apps_component_framework_for_canvas_apps                = try(settings.iscustomcontrolsincanvasappsenabled, local.current_settings[name].features.power_apps_component_framework_for_canvas_apps, null)
        enable_copilot_answer_control                                 = try(settings.enablecopilotanswercontrol, local.current_settings[name].features.enable_copilot_answer_control, null)
        enable_ai_powered_chat                                        = try(local.on_off_default[settings.appcopilotenabled], local.current_settings[name].features.enable_ai_powered_chat, null)
        ai_form_fill_automatic_suggestions                            = try(local.on_off_default[settings.formpredictenabled], local.current_settings[name].features.ai_form_fill_automatic_suggestions, null)
        ai_form_fill_smart_paste_and_file_suggestions                 = try(local.on_off_default[settings.formpredictsmartpasteenabledonbydefault], local.current_settings[name].features.ai_form_fill_smart_paste_and_file_suggestions, null)
        ai_form_fill_toolbar                                          = try(local.on_off_default[settings.formfillbaruxenabled], local.current_settings[name].features.ai_form_fill_toolbar, null)
        natural_language_grid_and_view_search                         = try(local.view_search_users[settings.nlgridsearchsetting], local.current_settings[name].features.natural_language_grid_and_view_search, null)
        allow_ai_to_generate_charts                                   = try(local.on_off_auto[settings.nlchartdatavisualizationsetting], local.current_settings[name].features.allow_ai_to_generate_charts, null)
      } : null
      security = contains(local.sent_setting_blocks[name], "security") ? {
        enable_ip_based_cookie_binding              = try(settings.enableipbasedcookiebinding, local.current_settings[name].security.enable_ip_based_cookie_binding, null)
        enable_ip_based_firewall_rule               = try(settings.enableipbasedfirewallrule, local.current_settings[name].security.enable_ip_based_firewall_rule, null)
        enable_ip_based_firewall_rule_in_audit_mode = try(settings.enableipbasedfirewallruleinauditmode, local.current_settings[name].security.enable_ip_based_firewall_rule_in_audit_mode, null)
        allow_application_user_access               = try(settings.allowapplicationuseraccess, local.current_settings[name].security.allow_application_user_access, null)
        allow_microsoft_trusted_service_tags        = try(settings.allowmicrosofttrustedservicetags, local.current_settings[name].security.allow_microsoft_trusted_service_tags, null)
        allowed_ip_range_for_firewall               = try(toset(split(",", settings.allowediprangeforfirewall)), local.current_settings[name].security.allowed_ip_range_for_firewall, null)
        allowed_service_tags_for_firewall           = try(toset(split(",", settings.allowedservicetagsforfirewall)), local.current_settings[name].security.allowed_service_tags_for_firewall, null)
        reverse_proxy_ip_addresses                  = try(toset(split(",", settings.reverseproxyipaddresses)), local.current_settings[name].security.reverse_proxy_ip_addresses, null)
      } : null
    }
  }
  has_changed_settings = {
    for name, settings in local.environment_settings : name => jsonencode(settings) != jsonencode(local.current_settings[name])
  }
}

resource "powerplatform_environment_settings" "this" {
  for_each = local.organization_settings

  environment_id       = local.environment_ids[each.key]
  audit_and_logs       = local.environment_settings[each.key].audit_and_logs
  email                = local.environment_settings[each.key].email
  privacy_and_security = local.environment_settings[each.key].privacy_and_security

  # When the features are left out, this block shows a change in every plan. Without the whole block, the provider sends the
  # features that it read from the tenant, and the service refuses those when the group locks them. So then the block is only
  # here when there is something to change.
  product = contains(local.sent_setting_blocks[each.key], "features") || local.has_changed_settings[each.key] ? {
    behavior_settings = local.environment_settings[each.key].behavior_settings
    features          = local.environment_settings[each.key].features
    security          = local.environment_settings[each.key].security
  } : null
}
