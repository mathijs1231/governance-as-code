# Only the settings in configuration/tenant-settings.yaml are managed. The rest of the tenant stays as it is.
resource "powerplatform_tenant_settings" "this" {
  for_each = local.tenant_settings

  disable_capacity_allocation_by_environment_admins     = try(each.value.disableCapacityAllocationByEnvironmentAdmins, null)
  disable_environment_creation_by_non_admin_users       = try(each.value.disableEnvironmentCreationByNonAdminUsers, null)
  disable_newsletter_sendout                            = try(each.value.disableNewsletterSendout, null)
  disable_nps_comments_reachout                         = try(each.value.disableNPSCommentsReachout, null)
  disable_portals_creation_by_non_admin_users           = try(each.value.disablePortalsCreationByNonAdminUsers, null)
  disable_support_tickets_visible_by_all_users          = try(each.value.disableSupportTicketsVisibleByAllUsers, null)
  disable_survey_feedback                               = try(each.value.disableSurveyFeedback, null)
  disable_trial_environment_creation_by_non_admin_users = try(each.value.disableTrialEnvironmentCreationByNonAdminUsers, null)

  # The YAML uses Microsoft's names (powerApps.disableShareWithEveryone), the provider the same names in
  # snake case (power_apps.disable_share_with_everyone). The provider ignores a name it does not know,
  # so tenant-settings.schema.json lists every name that is allowed.
  power_platform = {
    for section, settings in try(each.value.powerPlatform, {}) :
    lower(replace(section, "/([a-z])([A-Z])/", "$${1}_$${2}")) => {
      for name, value in settings :
      lower(replace(name, "/([a-z])([A-Z])/", "$${1}_$${2}")) => value
    }
  }
}

resource "azuread_group" "this" {
  for_each = { for key, group in local.security_groups : key => group if group.mode == "create" }

  display_name            = each.value.displayName
  description             = try(each.value.description, null)
  mail_nickname           = try(each.value.mailNickname, null)
  security_enabled        = true
  prevent_duplicate_names = true

  lifecycle {
    # Members and extra owners are managed in Entra, not here.
    ignore_changes = [members, owners]
  }
}

locals {
  security_group_ids = tomap(merge(
    { for key, group in local.security_groups : "@group:${key}" => group.objectId if group.mode == "reference" },
    { for key, group in azuread_group.this : "@group:${key}" => group.object_id },
  ))
}
