# Architecture

## Product and clients

| | Product repository (this one) | Client repository |
|---|---|---|
| Visibility | Public | Private, in the client's Azure DevOps |
| Contains | Terraform code, scripts, pipeline stages, schemas, tests, examples | YAML settings, two short pipelines, `variables.yml` |
| Changes when | The product gets a new feature or fix | The client's tenant has to change |
| Version | A Git tag, such as `v0.1.0` | Pins one product tag in `pipelines/*.yml` |

A client moves to a new product version by changing the tag in a pull request. The plan in that pull request shows what
the new version would do to the tenant.

Every client has its own service connection, identity, approval and state storage, all inside the client's own tenant. No
identity or state is shared between clients.

## From file to tenant

| Step | Where | Access to the tenant |
|---|---|---|
| Check the YAML files | `Test-Configuration.ps1` in the Validate stage | None |
| Make the plan | `Invoke-Terraform.ps1` in the Plan stage | Reads |
| Stop on deletions | `Test-TerraformPlan.ps1` in the Plan stage | None |
| Approve | Check on the Azure DevOps environment | None |
| Apply the saved plan | `Invoke-Terraform.ps1` in the Apply stage | Writes |

The Apply stage carries out the saved plan and does not make a new one. If the state changed after the plan was made,
Terraform rejects the plan and the pipeline has to run again.

## The YAML files

| File | Describes |
|---|---|
| `environments/_tenant.yaml` | Defaults, allowed regions and naming rules |
| `environments/*.yaml`, `environments/sandboxes/*.yaml` | One environment per file |
| `configuration/environment-groups.yaml` | Environment groups, with their profile and backup retention |
| `configuration/tenant-settings.yaml` | Settings of the whole tenant |
| `configuration/security/` | Entra groups, Dataverse roles for those groups, and application users |
| `policies/managed-environment/` | Managed Environment profiles that the groups use |
| `policies/advanced-connector-policies/` | Allowed connectors per environment group |
| `policies/compliance/rules.yaml` | Compliance rules that differ for this client |
| `dlp/policies/`, `dlp/connector-groups/`, `dlp/exceptions/` | DLP policies, reusable lists of connectors, and temporary exceptions |

Only `_tenant.yaml` and one environment are required. What a client leaves out is not managed, so a client can start with
one sandbox and add the rest later. Files refer to each other by file name without `.yaml`, or by `key` where one file holds
a list.

## Protection against deletion

- **All resources:** a plan with a deletion fails, unless someone starts `platform-provision` with *Allow deletions*. A
  change that makes Terraform delete and recreate an environment counts as a deletion.
- **Production environments:** these use a separate Terraform resource with `prevent_destroy`. Removing the file, or
  allowing deletions, does not delete the environment. The plan fails instead.

## Sign-in

The pipelines use one Azure service connection with workload identity federation, so there is no stored secret. The same
identity signs in to Power Platform, Microsoft Entra and the state storage.

## State

Terraform records what it manages in a state file. It holds IDs and settings of the tenant, so it lives in a private Azure
Storage account of the client and never in Git.
