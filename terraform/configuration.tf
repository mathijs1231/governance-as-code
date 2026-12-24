# Reads the client's YAML files. A file name without .yaml is the name that other files refer to.
# Folders and files are looked up with fileset, so an optional file may be missing but a broken one
# still stops the plan. A list such as configuration/security/groups.yaml can also be split over files in
# a folder with the same name, configuration/security/groups/.
locals {
  tenant = yamldecode(file("${var.configuration_root}/environments/_tenant.yaml"))

  environments = {
    for path in setunion(
      fileset(var.configuration_root, "environments/*.yaml"),
      fileset(var.configuration_root, "environments/sandboxes/*.yaml"),
    ) : trimsuffix(basename(path), ".yaml") => yamldecode(file("${var.configuration_root}/${path}"))
    if basename(path) != "_tenant.yaml"
  }

  environment_groups = {
    for group in flatten([
      for path in setunion(fileset(var.configuration_root, "configuration/environment-groups.yaml"), fileset(var.configuration_root, "configuration/environment-groups/*.yaml")) :
      yamldecode(file("${var.configuration_root}/${path}")).groups
    ]) : group.key => group
  }

  managed_environment_profiles = {
    for path in fileset(var.configuration_root, "policies/managed-environment/*.yaml") :
    trimsuffix(basename(path), ".yaml") => yamldecode(file("${var.configuration_root}/${path}"))
  }

  # One policy per environment group, which is why the group is the key.
  advanced_connector_policies = {
    for policy in [
      for path in fileset(var.configuration_root, "policies/advanced-connector-policies/*.yaml") :
      yamldecode(file("${var.configuration_root}/${path}"))
    ] : policy.environmentGroup => policy
  }

  tenant_settings = {
    for path in fileset(var.configuration_root, "configuration/tenant-settings.yaml") :
    "tenant" => yamldecode(file("${var.configuration_root}/${path}")).settings
  }

  security_groups = {
    for group in flatten([
      for path in setunion(fileset(var.configuration_root, "configuration/security/groups.yaml"), fileset(var.configuration_root, "configuration/security/groups/*.yaml")) :
      yamldecode(file("${var.configuration_root}/${path}")).groups
    ]) : group.key => group
  }

  role_assignments = {
    for assignment in flatten([
      for path in setunion(fileset(var.configuration_root, "configuration/security/role-assignments.yaml"), fileset(var.configuration_root, "configuration/security/role-assignments/*.yaml")) :
      yamldecode(file("${var.configuration_root}/${path}")).assignments
    ]) : "${assignment.environment}/${trimprefix(assignment.group, "@group:")}" => assignment
  }

  application_users = {
    for user in flatten([
      for path in setunion(fileset(var.configuration_root, "configuration/security/app-users.yaml"), fileset(var.configuration_root, "configuration/security/app-users/*.yaml")) :
      yamldecode(file("${var.configuration_root}/${path}")).applicationUsers
    ]) : user.name => user
  }

  connector_groups = tomap({
    for path in fileset(var.configuration_root, "dlp/connector-groups/*.yaml") :
    "@set:${trimsuffix(basename(path), ".yaml")}" => tolist(yamldecode(file("${var.configuration_root}/${path}")).connectors)
  })

  dlp_policies = {
    for path in fileset(var.configuration_root, "dlp/policies/*.yaml") :
    trimsuffix(basename(path), ".yaml") => yamldecode(file("${var.configuration_root}/${path}"))
  }

  # An exception counts until the end of its last day (UTC). The next plan after that takes it out.
  active_dlp_exceptions = [
    for exception in [
      for path in fileset(var.configuration_root, "dlp/exceptions/*.yaml") :
      yamldecode(file("${var.configuration_root}/${path}"))
    ] : exception
    if timecmp("${exception.expires}T23:59:59Z", plantimestamp()) >= 0
  ]
}
