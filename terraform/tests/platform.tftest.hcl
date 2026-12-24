# Runs offline: the provider is simulated, so nothing is sent to a tenant.
mock_provider "powerplatform" {}

run "example_client" {
  command = apply

  variables {
    configuration_root = "../client-template"
  }

  assert {
    condition     = keys(powerplatform_environment.sandbox) == ["dev"] && length(powerplatform_environment.production) == 0
    error_message = "The example must create exactly one sandbox, named dev."
  }

  assert {
    condition = (
      powerplatform_environment.sandbox["dev"].location == "europe" &&
      powerplatform_environment.sandbox["dev"].dataverse.currency_code == "EUR" &&
      powerplatform_environment.sandbox["dev"].dataverse.language_code == 1033
    )
    error_message = "An environment must take location, currency and language from _tenant.yaml."
  }

  assert {
    condition = (
      powerplatform_data_loss_prevention_policy.this["sandbox-baseline"].environment_type == "OnlyEnvironments" &&
      powerplatform_data_loss_prevention_policy.this["sandbox-baseline"].environments == toset([powerplatform_environment.sandbox["dev"].id])
    )
    error_message = "The policy must apply to the dev environment and nothing else."
  }

  assert {
    condition     = powerplatform_data_loss_prevention_policy.this["sandbox-baseline"].default_connectors_classification == "General"
    error_message = "NonBusiness must become General, the name the policy API uses."
  }

  assert {
    condition = contains(
      [for connector in powerplatform_data_loss_prevention_policy.this["sandbox-baseline"].blocked_connectors : connector.id],
      "/providers/Microsoft.PowerApps/apis/shared_dropbox"
    )
    error_message = "Connectors must be passed on with their full ID."
  }

  assert {
    condition = {
      for pattern in powerplatform_data_loss_prevention_policy.this["sandbox-baseline"].custom_connectors_patterns :
      pattern.order => pattern.host_url_pattern
    } == { 1 = "https://*.contoso.com", 2 = "*" }
    error_message = "Custom connector patterns must keep the order of the file."
  }
}

run "sandbox_and_production" {
  command = plan

  # Its own state, so this run does not depend on the one above.
  state_key = "two_environments"

  variables {
    configuration_root = "./tests/two-environments"
  }

  assert {
    condition     = keys(powerplatform_environment.sandbox) == ["dev"] && keys(powerplatform_environment.production) == ["prod"]
    error_message = "Production environments must use the resource that cannot be deleted."
  }

  assert {
    condition     = powerplatform_environment.production["prod"].dataverse.currency_code == "USD"
    error_message = "A value in an environment file must win over the default in _tenant.yaml."
  }
}
