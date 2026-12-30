# Business lines

A business line, such as Finance, has its own environments, rules and connectors. Two kinds of files decide what it gets:

| File | Holds |
|---|---|
| `configuration/blueprint.yaml` | The standard: what every business line gets |
| `business-lines/<name>.yaml` | Only what is different for one business line |

Every run combines the two. So one change in the blueprint reaches all business lines, and one change in the file of a business
line reaches only that one.

## Add a business line

Start the `new-environments` pipeline, see [the form](environments.md#create-environments-with-the-form). It opens a pull request
with one file, or adds stages to the file that is there. You can also write the file yourself:

```yaml
purpose: Apps and agents for Finance
owner: finance-lead@contoso.com
stages: [dev, test, prod]
```

These three lines are enough. The file name is the short name: 2 to 15 lowercase letters and digits. This file, `finance.yaml`,
stands for the environments `finance-dev`, `finance-test` and `finance-prod`, and for everything that belongs to them:

| Part | One for each |
|---|---|
| Environment | Stage |
| Entra group that gives access, with its Dataverse roles | Stage |
| Environment group with its rules | Business line |
| Advanced connector policy, with the connectors that can be used | Business line |
| Data policy, for what that one does not cover: HTTP and custom connectors | Business line |

So DEV, TEST, ACC and PROD have the same rules and connectors. PROD cannot be stricter than DEV there. Settings that are not a
rule of the group, such as how long audit logs are kept, can differ for each stage.

## Say what is different

All three parts are optional. [The example](../../examples/contoso/business-lines/finance.yaml) has one of each.

```yaml
# Connectors, for all environments of this business line.
connectors:
  allow: [shared_sql, Http]
  block: [shared_teams]

# Rules of its environment group, in the format of configuration/environment-groups/.
groupRules:
  managedEnvironment:
    overrides:
      limitSharingMode: excludeSharingToSecurityGroups
      maxLimitUserSharing: 50

# Settings of one environment, in the format of environments/.
environmentSettings:
  prod:
    organizationSettings:
      auditretentionperiodv2: 2555
```

- **Connectors.** `allow` adds to the standard, and `block` takes away. Both accept `@set:<file>` for a list in
  `dlp/connector-groups/`. For a connector that is only needed for a while, use [an
  exception](environments.md#allow-a-connector-for-a-limited-time).
- **HTTP.** `Http` stands for HTTP requests. `HttpRequestReceived` and `HttpWebhook` are for flows that start with one. These three
  change the data policy, because an advanced connector policy does not cover them.
- **Values.** What you write here wins from the standard, and the rest of the standard stays. A list replaces the whole list.
- **Settings of a group.** When a group sets [a setting for all its
  environments](settings.md#set-a-setting-once-for-all-environments-of-a-group), change it under `groupRules`, and not under
  `environmentSettings`.
- **Settings.** [Read and change settings](settings.md) lists all of them. What is not under `organizationSettings` goes in
  `otherSettings`, under `overrides`.

Do not add `region`, `currency` or `language` to an environment that exists. Those cannot change, so Terraform would delete the
environment and create a new one. The pipeline stops at such a plan.

## Connectors that nobody may add

List them in the blueprint. The check then refuses every business line that allows one, and every exception for one:

```yaml
neverAllowConnectors:
  - '@set:high-risk'
  - HttpWebhook
```

## Add one more environment

For an environment next to DEV, TEST, ACC and PROD, such as a lab, use the form with the name of the business line under *Group and
policies*. The environment gets files of its own and joins the group of the business line, so the same rules and
connectors apply to it.

## See what a business line stands for

- **In a pipeline run:** the artifact `settings` has all files, as Terraform reads them. The plan shows what changes in the tenant.
- **On your computer:** `Expand-BusinessLine.ps1` writes the same files to a folder.

  ```powershell
  ./scripts/configuration/Expand-BusinessLine.ps1 -ConfigurationRoot <path to the client's repository> -Destination ./out
  ```

Do not add these files to the repository.

## Turn existing environments into a business line

This works for environments that the form made earlier, such as `hr-dev` and `hr-prod`, with a group of their own:

1. Add `business-lines/hr.yaml` with the same purpose, owner and stages.
2. Delete the files that it replaces: everything with the names of these environments and their group.
3. Compare the plan. If you changed those files earlier, add these changes to `business-lines/hr.yaml` until the plan shows no
   changes.

## Remove a stage or a business line

Take the stage out of `stages`, or delete the file. The pipeline stops, because the plan deletes something. Start
`platform-provision` by hand with *Allow deletions*. Terraform refuses to delete production environments, even then.

## Let a business line approve its own changes

Azure Repos can add [a required reviewer for some
files](https://learn.microsoft.com/azure/devops/repos/git/branch-policies#automatically-include-reviewers). In the branch policies
of `main`, add the approver with the path filter `/business-lines/finance.yaml`. This needs no change in the files.
