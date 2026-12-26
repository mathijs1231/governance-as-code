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
      # Without a value in the file, the provider does not change the generative AI settings. The cadence, administration
      # mode and background operations then get its default: Moderate, off and on.
      cadence                          = try(environment.updateCadence, null)
      allow_bing_search                = try(environment.generativeAi.bingSearch, null)
      allow_flex_routing               = try(environment.generativeAi.flexRouting, null)
      allow_microsoft_365_services     = try(environment.generativeAi.microsoft365Services, null)
      allow_moving_data_across_regions = try(environment.generativeAi.moveDataAcrossRegions, null)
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

  # As soon as the provider gets one setting of a block, it also sends the others in that block, with its own defaults. So
  # an environment only gets the blocks that its file uses. A block with a setting that a rule of the group locks stays out
  # too, because the service refuses the whole request, even when the value is the same.
  setting_blocks = {
    audit       = ["isauditenabled", "isuseraccessauditenabled", "isreadauditenabled", "auditretentionperiodv2"]
    trace_log   = ["plugintracelogsetting"]
    email       = ["maxuploadfilesize"]
    attachments = ["blockedattachments"]
    behavior    = ["bounddashboarddefaultcardexpanded"]
    features = [
      "blockaccesstosessiontranscriptsforcopilotstudio", "blocktranscriptrecordingforcopilotstudio",
      "enablecopilotstudiosharedatawithvivainsights", "enablecopilotstudiocrossgeosharedatawithvivainsights",
      "paipreviewscenarioenabled", "aipromptsenabled", "powerappsmakerbotenabled", "iscustomcontrolsincanvasappsenabled",
      "enablecopilotanswercontrol", "appcopilotenabled", "formpredictenabled", "formpredictsmartpasteenabledonbydefault",
      "formfillbaruxenabled", "nlgridsearchsetting", "nlchartdatavisualizationsetting",
    ]
    # The service refuses this block for an environment that is not managed, even when it is empty.
    security = [
      "enableipbasedcookiebinding", "enableipbasedfirewallrule", "enableipbasedfirewallruleinauditmode", "allowapplicationuseraccess",
      "allowmicrosofttrustedservicetags", "allowediprangeforfirewall", "allowedservicetagsforfirewall", "reverseproxyipaddresses",
    ]
  }
  settings_of_group = {
    for name, environment in local.environments : name => flatten([
      for values in values(try(local.environment_groups[environment.environmentGroup].otherRules, {})) : [for setting in keys(values) : lower(setting)]
    ])
  }
  sent_setting_blocks = {
    for name, settings in local.organization_settings : name => [
      for block, names in local.setting_blocks : block
      if length(setintersection(keys(settings), names)) > 0 && length(setintersection(local.settings_of_group[name], names)) == 0
    ]
  }

  # Dataverse stores these choices as a number, and the provider has a word for each.
  plugin_trace_logs = ["Off", "Exception", "All"]
  on_off_default    = ["Default", "Off", "On"]
  on_off_auto       = ["Off", "Auto", "On"]
  view_search_users = ["UserAsFeatureBecomesAvailable", "NoOne", "AllUsers"]
}

# The files use the names and values of Dataverse, which are also what the export-settings pipeline reads.
resource "powerplatform_environment_settings" "this" {
  for_each = { for name, settings in local.organization_settings : name => settings if length(local.sent_setting_blocks[name]) > 0 }

  environment_id = local.environment_ids[each.key]

  audit_and_logs = length(setintersection(local.sent_setting_blocks[each.key], ["audit", "trace_log"])) > 0 ? {
    plugin_trace_log_setting = try(local.plugin_trace_logs[each.value.plugintracelogsetting], null)
    audit_settings = contains(local.sent_setting_blocks[each.key], "audit") ? {
      is_audit_enabled             = try(each.value.isauditenabled, null)
      is_user_access_audit_enabled = try(each.value.isuseraccessauditenabled, null)
      is_read_audit_enabled        = try(each.value.isreadauditenabled, null)
      log_retention_period_in_days = try(each.value.auditretentionperiodv2, null)
    } : null
  } : null

  email = contains(local.sent_setting_blocks[each.key], "email") ? {
    email_settings = {
      max_upload_file_size_in_bytes = each.value.maxuploadfilesize
    }
  } : null

  privacy_and_security = contains(local.sent_setting_blocks[each.key], "attachments") ? {
    blocked_attachment_extensions = compact([for extension in split(";", each.value.blockedattachments) : trimspace(extension)])
  } : null

  product = length(setintersection(local.sent_setting_blocks[each.key], ["behavior", "features", "security"])) > 0 ? {
    behavior_settings = contains(local.sent_setting_blocks[each.key], "behavior") ? {
      show_dashboard_cards_in_expanded_state = each.value.bounddashboarddefaultcardexpanded
    } : null
    features = contains(local.sent_setting_blocks[each.key], "features") ? {
      # Dataverse stores the first two as a block, the provider as a permission.
      enable_access_to_session_transcripts_for_copilot_studio       = try(!each.value.blockaccesstosessiontranscriptsforcopilotstudio, null)
      enable_transcript_recording_for_copilot_studio                = try(!each.value.blocktranscriptrecordingforcopilotstudio, null)
      enable_copilot_studio_share_data_with_viva_insights           = try(each.value.enablecopilotstudiosharedatawithvivainsights, null)
      enable_copilot_studio_cross_geo_share_data_with_viva_insights = try(each.value.enablecopilotstudiocrossgeosharedatawithvivainsights, null)
      enable_preview_and_experimental_ai_models                     = try(each.value.paipreviewscenarioenabled, null)
      enable_ai_prompts                                             = try(each.value.aipromptsenabled, null)
      enable_powerapps_maker_bot                                    = try(each.value.powerappsmakerbotenabled, null)
      power_apps_component_framework_for_canvas_apps                = try(each.value.iscustomcontrolsincanvasappsenabled, null)
      enable_copilot_answer_control                                 = try(each.value.enablecopilotanswercontrol, null)
      enable_ai_powered_chat                                        = try(local.on_off_default[each.value.appcopilotenabled], null)
      ai_form_fill_automatic_suggestions                            = try(local.on_off_default[each.value.formpredictenabled], null)
      ai_form_fill_smart_paste_and_file_suggestions                 = try(local.on_off_default[each.value.formpredictsmartpasteenabledonbydefault], null)
      ai_form_fill_toolbar                                          = try(local.on_off_default[each.value.formfillbaruxenabled], null)
      natural_language_grid_and_view_search                         = try(local.view_search_users[each.value.nlgridsearchsetting], null)
      allow_ai_to_generate_charts                                   = try(local.on_off_auto[each.value.nlchartdatavisualizationsetting], null)
    } : null
    security = contains(local.sent_setting_blocks[each.key], "security") ? {
      enable_ip_based_cookie_binding              = try(each.value.enableipbasedcookiebinding, null)
      enable_ip_based_firewall_rule               = try(each.value.enableipbasedfirewallrule, null)
      enable_ip_based_firewall_rule_in_audit_mode = try(each.value.enableipbasedfirewallruleinauditmode, null)
      allow_application_user_access               = try(each.value.allowapplicationuseraccess, null)
      allow_microsoft_trusted_service_tags        = try(each.value.allowmicrosofttrustedservicetags, null)
      allowed_ip_range_for_firewall               = try(split(",", each.value.allowediprangeforfirewall), null)
      allowed_service_tags_for_firewall           = try(split(",", each.value.allowedservicetagsforfirewall), null)
      reverse_proxy_ip_addresses                  = try(split(",", each.value.reverseproxyipaddresses), null)
    } : null
  } : null

  depends_on = [powerplatform_environment_application_admin.pipeline]
}
