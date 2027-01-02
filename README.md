# Governance as Code for Power Platform and Copilot Studio

Manage Power Platform with files in Git. You describe environments, access, tenant settings and connector policies in YAML.
Azure DevOps pipelines show what would change, wait for approval and then apply it with
[Microsoft's Terraform provider](https://registry.terraform.io/providers/microsoft/power-platform/latest).

This repository is the product: the code that every client shares. Each client has a private repository with only its own
settings, its own Terraform state and a pinned product version.

> **Status:** the pipelines have created a first environment with its group and data policy in a test tenant. Most other parts
> were only tested offline. [Limitations](docs/limitations.md) lists what is unproven and what is not built.

## What it manages

- Tenant settings
- Environments, including existing ones and personal sandboxes, with settings for auditing, AI, Copilot Studio and security
- Environment groups with all their rules, such as sharing limits, AI, transcripts, content security policy and advanced
  connector policies
- Data policies for what those do not cover: HTTP, custom connectors, and rules for actions and endpoints
- Exceptions for a connector, with an end date
- Entra security groups, Dataverse security roles and application users
- Solutions with agents, flows and apps, from DEV to production

## One standard, one small file for each business line

`configuration/blueprint.yaml` holds the standard: the environments, access, rules and connectors that every business line gets.
A business line is one file with only what is different, such as `business-lines/finance.yaml`:

```yaml
purpose: Apps and agents for Finance
owner: finance-lead@contoso.com
stages: [dev, test, prod]
connectors:
  allow: [shared_sql]
```

Change the standard, and all business lines follow. [Business lines](docs/runbooks/business-lines.md) explains what you can
put in the file.

The `new-environments` pipeline has a form that writes this file for you, with DEV, TEST, ACC and PROD (DTAP, in Dutch OTAP)
or only some of them. `new-developer-environment` has a shorter form, for a developer environment for one person.
[Create and change environments](docs/runbooks/environments.md) explains both forms.

## Move solutions from DEV to production

The `new-solution` pipeline gives each solution an export and a deploy pipeline of its own. The export gets the solution from DEV,
unpacks it and opens a pull request, where `pr-validate` builds it and runs the solution checker. After the merge, the deploy pipeline
brings it to TEST, and then to ACC and PROD with an approval before each. It checks that flows are on and agents are published, and can test
the agents first, in an environment of their own.
[Export and deploy solutions](docs/runbooks/solutions.md) explains the steps.

## See and change all settings

The `export-settings` pipeline reads the settings of every environment and environment group in the tenant. It opens a pull
request with an overview, and adds the settings to the YAML files so that you can change them there.
[Read and change settings](docs/runbooks/settings.md) lists all settings and where they go.

## How a change reaches the tenant

1. You change a YAML file, or let one of the forms do that, and open a pull request in the client's repository.
2. `pr-validate` checks the files and adds the Terraform plan to the run, so reviewers see what would change.
3. After the merge, `platform-provision` combines the standard with the business lines, makes a new plan and waits for
   approval. The plan also covers the group rules and environment settings that Terraform cannot set.
4. After approval it applies exactly that plan, and keeps the plan and the log as evidence.

`platform-provision` also runs every day. If somebody changed the tenant by hand, or an exception expired, it asks for
approval to correct that.

A plan that deletes something stops `platform-provision` unless you allow deletions for that run. Terraform refuses to delete
production environments in all cases.

## Repository structure

| Path | Content |
|---|---|
| [`client-template/`](client-template) | Starting point for a client's repository: one sandbox with its group and policies, the blueprint for business lines and the pipelines |
| [`examples/contoso/`](examples/contoso) | Complete example of a client's settings, to copy parts from |
| [`configuration/schemas/`](configuration/schemas) | JSON schemas for the YAML files |
| [`terraform/`](terraform) | Turns the YAML files into Power Platform and Entra resources, with offline tests |
| [`scripts/`](scripts) | Configuration check, business lines, new environments, settings export, plan check and the scripts that run Terraform and move solutions |
| [`templates/`](templates) | Azure Pipelines stages that the client's pipelines call |
| [`tests/`](tests) | Pester tests for the scripts, pipelines and links |
| [`docs/`](docs) | Architecture, limitations, decisions and setup |

## Quick start

1. Read [Architecture](docs/architecture.md) and [Limitations](docs/limitations.md).
2. Follow [Set up a client](docs/runbooks/bootstrap.md) for a test tenant first.
3. Add the first business line with the `new-environments` pipeline.

## Local validation

Requires PowerShell 7.6+ and [Terraform 1.17](https://developer.hashicorp.com/terraform/install). Nothing here signs in to
a tenant.

```powershell
Install-Module powershell-yaml -RequiredVersion 0.4.12 -Scope CurrentUser
Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser
Install-Module PSScriptAnalyzer -Scope CurrentUser

./scripts/validation/Test-Configuration.ps1                         # schemas, references and compliance rules
Invoke-Pester ./tests -Output Detailed                              # scripts, pipelines and links
Invoke-ScriptAnalyzer -Path ./scripts -Recurse -Settings ./PSScriptAnalyzerSettings.psd1

terraform -chdir=terraform init -backend=false
terraform -chdir=terraform validate
terraform -chdir=terraform test                                     # simulated providers
```

To check a client's files, add `-ConfigurationRoot <path to the client's repository>` to the first script.

## Documentation

* [Architecture](docs/architecture.md) · [Limitations](docs/limitations.md) · [Compliance rules](docs/compliance-rules.md)
* [What changed from the PowerShell version](docs/from-powershell.md)
* Decision: [Terraform provider instead of a custom module](docs/adr/0001-terraform-provider.md)
* Runbooks: [Set up a client](docs/runbooks/bootstrap.md) · [Business lines](docs/runbooks/business-lines.md) ·
  [Create and change environments](docs/runbooks/environments.md) · [Export and deploy solutions](docs/runbooks/solutions.md) ·
  [Read and change settings](docs/runbooks/settings.md) · [Where Terraform keeps its state](docs/runbooks/state.md)
