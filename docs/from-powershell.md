# What changed from the PowerShell version

The first version compared the YAML files with the tenant in a PowerShell module of its own. Terraform now does that. The
YAML files kept their folders and most of their fields.

## Where each part went

| PowerShell version | Now |
|---|---|
| `Invoke-TenantReconcile` (tenant settings, environment groups) | `terraform/tenant.tf` and `terraform/environments.tf` |
| `Invoke-EnvironmentReconcile` | `terraform/environments.tf` |
| Security groups, role assignments, application users | `terraform/tenant.tf` and `terraform/access.tf` |
| `Invoke-DlpReconcile` | `terraform/dlp.tf` |
| `Invoke-AcpReconcile` and the manual approval for the portal | `terraform/environments.tf`, no manual step |
| `Invoke-DriftDetection` and its work item | Daily run of `platform-provision`, which asks for approval |
| `Test-Configuration` and the compliance rules | [`Test-Configuration.ps1`](../scripts/validation/Test-Configuration.ps1) and [Compliance rules](compliance-rules.md) |
| Evidence as JSON | The plan and the log of each run |
| `solution-build` (export) | The export pipeline of a solution |
| `solution-build` (build) and `solution-release` | The deploy pipeline of a solution |

## What works differently

- **Managed Environment settings belong to the group.** Microsoft locks these settings for environments in a group and
  does not support an exception for one environment. `managedEnvironment` and `backupRetentionDays` therefore moved from the
  environment files to `configuration/environment-groups.yaml`. An environment that needs other settings needs its own
  group.
- **Two profile settings are gone.** Group rules have no equivalent for `disableGroupSharing` and `excludeFromAnalysis`.
- **One approval per run.** The PowerShell version asked for an approval per environment. One plan now covers the whole
  tenant.
- **Expired sandboxes are reported, not deleted.** To delete one, remove its file and run `platform-provision` with *Allow
  deletions*. Make a backup first if you need one.
- **Developer environments have an owner instead of a security group.** The provider does not accept both.
- **Extra roles stay.** Terraform removes a role that you delete from the file, but does not notice a role that somebody
  added by hand. The `prune` setting did.
- **Names refer to files.** The file name replaces `key` and `name`, and an exception for a connector names the environment
  group.
- **Solutions use the Power Platform CLI**, with the service connection that Terraform uses. The Build Tools extension and
  its service connections are not needed any more.
- **Settings of a solution are plain values.** Tokens and Key Vault references in the deployment settings are gone. A
  secret belongs in an environment variable of the type Secret.
- **No backup and no separate solution check before an import.** Power Platform makes backups by itself, and the solution
  checker of a Managed Environment runs during the import.
- **Git keeps the history.** `version` and `changeReason` are gone. The pull request holds the reason for a change.

## Not carried over yet

These parts have no Terraform resource or belong to releases of agents:

- Agent manifests. Conversation tests are now test sets in Copilot Studio, see [Test the agents](runbooks/solutions.md#test-the-agents)
- Custom connectors
- The form that requests a personal sandbox with an end date. `new-developer-environment` creates a developer
  environment for one person, but does not ask for a date
- Restoring an environment from a backup
