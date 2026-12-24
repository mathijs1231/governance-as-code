terraform {
  required_version = "~> 1.17"

  required_providers {
    powerplatform = {
      source  = "microsoft/power-platform"
      version = "~> 4.3"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 3.10"
    }
  }

  # Each client has its own state. scripts/pipeline/Invoke-Terraform.ps1 supplies the storage account.
  backend "azurerm" {}
}

# Sign-in comes from POWER_PLATFORM_* and ARM_* environment variables, so no tenant details are needed here.
provider "powerplatform" {}
provider "azuread" {}
