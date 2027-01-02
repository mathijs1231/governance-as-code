# 1. Use Microsoft's Terraform provider instead of a custom module

- Status: accepted
- Date: 2026-12-24

## Context

The first design described a custom PowerShell module that compares YAML files with the tenant and applies the difference.
None of it was in this repository. The product has to work in one tenant first and at other clients after that, so the code
to maintain should stay small.

Microsoft's [provider for Power Platform](https://registry.terraform.io/providers/microsoft/power-platform/4.3.0) already
compares, plans and applies. Version 4.3.0 has resources for environments, environment groups, Managed Environments, tenant
settings, DLP policies, Advanced Connector Policies, application users, security roles and managed solutions. It has none for
custom connectors, publishing agents, testing agents or restoring backups.

## Decision

Use the provider for everything it covers. Write PowerShell only for the gaps and for checks around Terraform. Keep the YAML
files as the only thing a client edits, so clients do not need to know Terraform to request a change.

## Consequences

- Plan, apply and comparison with the tenant come with Terraform and need no code of our own.
- Every client needs a protected place for its state. See [Where Terraform keeps its state](../runbooks/state.md).
- Existing environments and policies have to be imported before Terraform can manage them.
- The provider's limits become ours. [Limitations](../limitations.md) lists them. There are two exceptions:
  - `Invoke-GroupRule.ps1` sets the rules of environment groups that the provider does not support. It can go when the provider
    [supports them](https://github.com/microsoft/terraform-provider-power-platform/issues/1360).
  - `Invoke-EnvironmentSetting.ps1` sets the Dataverse settings that the provider does not support, and the ones that it can only
    send together with one that the group locks, or that needs one from the group. It can go when the provider supports all of them
    and sends only what changes.
- Agent releases stay in separate pipelines, outside Terraform. See [Export and deploy solutions](../runbooks/solutions.md).
