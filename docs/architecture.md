# Architecture

## Product and clients

| | Product repository (this one) | Client repository |
|---|---|---|
| Visibility | Public | Private, in the client's Azure DevOps |
| Contains | Terraform code, scripts, pipeline stages, schemas, tests, examples | YAML settings, solutions, nine short pipelines and two for each solution, `variables.yml` |
| Changes when | The product gets a new feature or fix | The client's tenant has to change |
| Version | A Git tag, such as `v0.1.0` | Pins one product tag in the files in `pipelines/` |

A client moves to a new product version by changing the tag in a pull request. The plan in that pull request shows what
the new version would do to the tenant.

Every client has its own service connection, identity, approval and state, all in the client's own Azure DevOps and tenant. No
identity or state is shared between clients.

## From file to tenant

The files come from a person who edits them, or from the pipelines `new-environments` and `new-developer-environment`, which have
no access to the tenant. All of them end in a pull request, and from there the steps are the same. In a run, each of them is a
step with its own name, so you can see where a run is and where it stopped:

| Step | Where | Access to the tenant |
|---|---|---|
| Check the YAML files, with a step for the format, the environments, the policies and the solutions | `Test-Configuration.ps1` in the Validate stage | None |
| Combine the blueprint with the business lines, and groups with their environments | `Expand-BusinessLine.ps1` in the Plan stage | None |
| Get the [state](runbooks/state.md) | `Sync-TerraformState.ps1` in the Plan stage | None |
| Make the plan | `Invoke-Terraform.ps1` in the Plan stage | Reads |
| Stop on deletions | `Test-TerraformPlan.ps1` in the Plan stage | None |
| Compare the group rules that Terraform does not support | `Invoke-GroupRule.ps1` in the Plan stage | Reads |
| Compare the environment settings that Terraform leaves out or does not support | `Invoke-EnvironmentSetting.ps1` in the Plan stage | Reads |
| Approve | Check on the Azure DevOps environment | None |
| Get and lock the state | `Sync-TerraformState.ps1` in the Apply stage | None |
| Apply the saved plan | `Invoke-Terraform.ps1` in the Apply stage | Writes |
| Save and unlock the state, also when the step before it failed | `Sync-TerraformState.ps1` in the Apply stage | None |
| Set those group rules | `Invoke-GroupRule.ps1` in the Apply stage | Writes |
| Set those environment settings | `Invoke-EnvironmentSetting.ps1` in the Apply stage | Writes |

`Expand-BusinessLine.ps1` copies the settings to a new folder, and adds the files that each business line stands for. It also
puts the `environmentSettings` of a group in the files of its environments. Terraform and the other scripts read that folder, so
they do not know about either. The Plan stage publishes it as the
artifact `settings`, and the Apply stage uses the same one. The check combines the files in the same way first.

The Apply stage carries out the saved plan and does not make a new one. If the state changed after the plan was made,
Terraform rejects the plan and the pipeline has to run again.

The group rules in `otherRules` have no Terraform state, and neither have the settings of an environment in
[`otherSettings`](runbooks/settings.md#the-other-settings-of-an-environment), and the ones that Terraform leaves out because its
group locks [a setting next to them](runbooks/settings.md#change-a-setting-of-one-environment). The two scripts
compare the files with the tenant themselves, save the differences next to the Terraform plan, and stop in the Apply stage if a
value is no longer what the plan showed. A value that is already the new one is fine: a new group rule can change a setting of
the environments in the group before the last script gets there.

## The YAML files

| File | Describes |
|---|---|
| `environments/_tenant.yaml` | Defaults, allowed regions and naming rules |
| `environments/*.yaml`, `environments/sandboxes/*.yaml` | One environment per file |
| `configuration/blueprint.yaml` | The standard: what every business line gets |
| `business-lines/*.yaml` | What is different for one business line, one file for each |
| `configuration/environment-groups.yaml` | Environment groups, with their profile and rules |
| `configuration/tenant-settings.yaml` | Settings of the whole tenant |
| `configuration/security/` | Entra groups, Dataverse roles for those groups, and application users |
| `policies/managed-environment/` | Managed Environment profiles that the groups use |
| `policies/environment-settings/` | Profiles with the other Dataverse settings that the environments use |
| `policies/advanced-connector-policies/` | The connectors that can be used, one file per environment group |
| `policies/connector-exceptions/` | Connectors that a group can use until a date |
| `policies/compliance/rules.yaml` | Compliance rules that differ for this client |
| `dlp/policies/` | Data policies, for what an advanced connector policy does not cover: HTTP and custom connectors |
| `dlp/connector-groups/` | Lists of connectors that the blueprint and business lines can refer to |
| `solutions/<name>/` | Where a solution goes, its settings for each environment, and its source. Not used by Terraform |

`export-settings` reads the tenant and writes what it finds in `inventory/`. Nothing reads that folder: it is an overview for
people. The pipeline can also add settings to the files of environments and environment groups, and always through a
pull request.

Only `_tenant.yaml` is required. What a client leaves out is not managed, so a client can start with one sandbox and add
the rest later.

`environment-groups.yaml` and the three files in `configuration/security/` hold a list. Each list can also be split over
files in a folder with the same name, such as `configuration/environment-groups/hr.yaml`. The files that a business line
stands for go in those folders of the artifact `settings`.

Files refer to each other by file name without `.yaml`, or by `key` where one file holds
a list.

## From DEV to production

Solutions do not go through Terraform. The provider can import one, but it cannot export a solution or publish an agent. Each solution
has an export and a deploy pipeline in `pipelines/solutions/<name>/`, so that each team has its own runs, rights and approvals.

| Step | Where | Access to the tenant |
|---|---|---|
| Write the environments and the two pipelines of a new solution | `Invoke-SolutionRequest.ps1` in `new-solution` | None |
| Create the variable group and the two pipelines in Azure DevOps | `New-SolutionPipeline.ps1` in `create-solution-pipelines`, after the merge | None |
| Publish the changes in DEV and export | `Export-Solution.ps1` in the export pipeline | Publishes customizations and reads, in DEV |
| Unpack, check all settings, and open a pull request or go on with the open one | `Export-Solution.ps1`, `Test-Configuration.ps1`, `Resume-PullRequest.ps1` and `New-PullRequest.ps1` in the export pipeline | None |
| Build and check the pull request | `Build-Solution.ps1` and `Test-Solution.ps1` in `pr-validate` | Runs the solution checker, with the rights in DEV |
| Add the test sets for every agent, pack as managed, stamp the version, and make the settings for each stage | `Build-Solution.ps1` in the Build stage | None |
| Approve ACC and PROD | Check on the Azure DevOps environment of the stage | None |
| Check what is there, import, publish the agents and check the flows, each in its own step | `Deploy-Solution.ps1` in the Eval, Test, Acc and Prod stages | Writes |
| Find the test sets, run them and judge the answers, if the solution asks for it | `Test-Agent.ps1` in the Eval stage, or in the Test stage without EVAL | Starts tests in Copilot Studio as the test account |
| Test one agent by hand | `Test-Agent.ps1` in `test-agent` | Starts a test in Copilot Studio as the test account, not in production |
| Keep the test account signed in | `Update-AgentTestSignIn.ps1` in `renew-agent-sign-in`, every month | Only signs in |

The scripts use the [Power Platform CLI](https://learn.microsoft.com/power-platform/developer/cli/introduction) and not
the Power Platform Build Tools, Microsoft's tasks for Azure DevOps. The CLI can use the service connection that is already
there. The Build Tools need an extension and a second kind of service connection.

A stage only runs when the stages before it succeeded. [`deploy-solutions.yml`](../templates/stages/deploy-solutions.yml)
checks that by name, because Azure DevOps skips a stage, and does not fail it, when nobody approves in time.

## Protection against deletion

- **All resources:** `platform-provision` stops at a plan with a deletion, unless someone starts it with *Allow deletions*. A
  change that makes Terraform delete and recreate an environment counts as a deletion. `pr-validate` shows deletions as
  warnings, because it changes nothing.
- **Production environments:** these use a separate Terraform resource with `prevent_destroy`. Removing the file, or
  allowing deletions, does not delete the environment. The plan fails instead.

## Sign-in

The pipelines use one Azure service connection with workload identity federation, so there is no stored secret for them. The same
identity signs in to Power Platform and Microsoft Entra, imports the solutions, and signs in to Azure Storage if the state
is kept there. Solutions have [service connections of their own](runbooks/solutions.md#a-service-connection-for-each-otap-line).

Testing agents is the exception, because Copilot Studio only lets a signed-in user do that. A client who wants those tests keeps
[the sign-in of a test account](runbooks/solutions.md#test-the-agents) as a secret in Azure DevOps. Only the Eval and Test
stages, `test-agent` and `renew-agent-sign-in` get it.

## State

Terraform records what it manages in a state file. By default `Sync-TerraformState.ps1` keeps it on the branch `terraform-state`
of the client's private repository, so a client needs nothing outside Azure DevOps for it. A lock on that branch stops two runs
from changing the tenant at the same time. A client can choose Azure Storage instead. The state holds IDs and settings of the
tenant, so it never goes into this public repository. [Where Terraform keeps its state](runbooks/state.md) compares both and
explains how to repair it.
