# Create and change environments

Everything here ends in a pull request in the client's repository. After the merge, `platform-provision` makes a plan,
waits for approval and applies it.

## Create environments with the form

In Azure DevOps, open the `new-environments` pipeline, choose **Run pipeline** and fill in the form:

| Field | Meaning |
|---|---|
| Short name | The [business line](business-lines.md), for example `hr`. The environments are then called `hr-dev`, `hr-test`, `hr-acc` and `hr-prod` in the files |
| What the environments are for | Goes into the description of the environments |
| Owner | Email address of the person or team that is responsible |
| DEV, TEST, ACC, PROD | Leave all four on for a complete set (DTAP, in Dutch OTAP), or choose one or more |
| Developer environment for the owner | For one person, see [Developer environments](#developer-environments). Turn the other four off if you only want this one |
| Groups and policies | `new` for a business line with its own. The name of a business line, such as `hr`, lets the environments join its groups |

The pull request contains one of these:

| You asked for | Files |
|---|---|
| A new business line | One file, `business-lines/<name>.yaml` |
| More stages for a business line that exists | The same file, with the new stages |
| Environments that join another business line | A file for each environment, its Entra group and its roles |
| A developer environment | A file for the environment, and the first time also its group and data policy |

[Business lines](business-lines.md) explains what a business line gets, and how to give it other rules and connectors.

After the environments exist, add the members to the new groups in Microsoft Entra. Until then only administrators can
open them. Everyone who uses an environment in a group needs a [premium
licence](https://learn.microsoft.com/power-platform/admin/managed-environment-licensing).

**Add a stage later:** run the pipeline again with the same name and only the new stage.

**Join a business line or not:** environments in the same groups have the same rules and connectors. Make a new business line
when it needs its own.

## Developer environments

An environment with `type: Developer` is meant for one person and does not use the tenant's Dataverse storage. Microsoft
[only allows managed ones](https://learn.microsoft.com/power-platform/important-changes-coming#deprecation-of-unmanaged-developer-environments-and-the-power-apps-developer-plan),
and one for each person.

Create one with the `new-environments` pipeline: turn on *Developer environment for the owner*, turn off the other four, and
fill in the sign-in name of that person as the owner. All developer environments share one environment group and its data policy.
The group makes them managed, and the pull request adds it the first time. No Entra group is needed, because the environment
belongs to the owner.

If your `configuration/blueprint.yaml` has no part `developer` yet, copy that part and the group `developers` from
[the client template](../../client-template/configuration/blueprint.yaml). To use a group that you already have, change
`environmentGroup` in that part. A data policy with `environmentGroups` in its `scope` also covers environments that join later.

## Change what exists

Edit the file, on a branch or directly in Azure Repos, and open a pull request.

| To change | Edit |
|---|---|
| Something for all business lines | `configuration/blueprint.yaml` |
| Something for one business line | `business-lines/<name>.yaml`, see [Business lines](business-lines.md) |
| Name, description, group or [settings](settings.md) of an environment | `environments/<name>.yaml` |
| Other Dataverse settings of every environment with a profile | `policies/environment-settings/<profile>.yaml` |
| Managed Environment settings of one group | `overrides` in `configuration/environment-groups/<group>.yaml` |
| [Other rules](settings.md#the-other-rules-of-an-environment-group) of one group | `otherRules` in the same file |
| Managed Environment settings of every group with a profile | `policies/managed-environment/<profile>.yaml` |
| Connectors in a data policy | `dlp/policies/<group>.yaml` |
| Connectors in an advanced connector policy | `policies/advanced-connector-policies/<group>.yaml` |
| One connector in one data policy, for a limited time | A file in `dlp/exceptions/`, see [the example](../../examples/contoso/dlp/exceptions/EXC-0001-azureblob-poc.yaml) |
| Roles of a security group | `configuration/security/role-assignments/<name>.yaml` |
| Members of a security group | Microsoft Entra, not the files |

In the policies, a connector has to be allowed in both the data policy and the advanced connector policy of its group.
Settings that you started with in one file, such as `configuration/environment-groups.yaml`, stay in that file.

Do not rename a file or change a `key`: Terraform then deletes the old one and creates a new one.

## Create only a group or a policy

Add the file yourself. [`examples/contoso/`](../../examples/contoso) has one of each kind:

- **Security group:** `configuration/security/groups/<name>.yaml`
- **Environment group with settings:** `configuration/environment-groups/<group>.yaml`
- **Advanced connector policy:** `policies/advanced-connector-policies/<group>.yaml`, for a group that exists
- **Data policy:** `dlp/policies/<name>.yaml`. Under `scope`, name `environments`, or `environmentGroups` to cover every
  environment in a group, also the ones that join later

## Remove an environment

For an environment of a business line, see [Remove a stage or a business
line](business-lines.md#remove-a-stage-or-a-business-line). For the others:

1. Delete every file with the name of the environment, such as `hr-test.yaml`.
2. If it was the last one in its environment group, also delete the files with the name of that group. The check fails
   while a data policy applies to nothing.
3. After the merge, `platform-provision` stops, because the plan deletes something. Start it by hand with *Allow
   deletions*.

Terraform refuses to delete production environments, even then.

The last environment can go too. Keep `environments/_tenant.yaml` and also delete every data policy that applies to nothing
anymore. The check then only warns that there are no environment files.
