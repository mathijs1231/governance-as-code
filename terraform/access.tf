# Dataverse access. Security roles go to Entra groups through a group team, and to service principals
# through an application user.
locals {
  # Values of the MembershipType column of the Dataverse team table.
  membership_types = {
    MembersAndGuests = 0
    Members          = 1
    Owners           = 2
    Guests           = 3
  }

  team_roles = {
    for entry in flatten([
      for key, assignment in local.role_assignments : [
        for role in assignment.roles : { team = key, environment = assignment.environment, role = role }
      ]
    ]) : "${entry.team}/${entry.role}" => entry
  }

  environment_application_users = {
    for entry in flatten([
      for name, user in local.application_users : [
        for environment in user.environments : { user = name, environment = environment, application_id = user.applicationId, roles = user.roles }
      ]
    ]) : "${entry.environment}/${entry.user}" => entry
  }

  application_user_roles = {
    for entry in flatten([
      for key, user in local.environment_application_users : [
        for role in user.roles : { user = key, environment = user.environment, role = role }
      ]
    ]) : "${entry.user}/${entry.role}" => entry
  }
}

# Dataverse fills in the name and the type of the team from the Entra group.
resource "powerplatform_data_record" "team" {
  for_each = local.role_assignments

  environment_id                = local.environment_ids[each.value.environment]
  table_logical_name            = "team"
  relationship_removal_behavior = "disassociate"

  columns = {
    azureactivedirectoryobjectid = local.security_group_ids[each.value.group]
    membershiptype               = local.membership_types[each.value.membershipType]
  }

  depends_on = [powerplatform_environment_application_admin.pipeline]
}

resource "powerplatform_security_role_assignment" "team" {
  for_each = local.team_roles

  environment_id     = local.environment_ids[each.value.environment]
  team_id            = powerplatform_data_record.team[each.value.team].id
  security_role_name = each.value.role
}

resource "powerplatform_application_user" "this" {
  for_each = local.environment_application_users

  environment_id = local.environment_ids[each.value.environment]
  application_id = each.value.application_id

  depends_on = [powerplatform_environment_application_admin.pipeline]
}

resource "powerplatform_security_role_assignment" "application_user" {
  for_each = local.application_user_roles

  environment_id     = local.environment_ids[each.value.environment]
  system_user_id     = powerplatform_application_user.this[each.value.user].system_user_id
  security_role_name = each.value.role
}
