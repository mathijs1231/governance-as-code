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
| Group and policies | `new` for a business line with its own. The name of a business line, such as `hr`, lets the environments join its group |

The pull request contains one of these:

| You asked for | Files |
|---|---|
| A new business line | One file, `business-lines/<name>.yaml` |
| More stages for a business line that exists | The same file, with the new stages |
| Environments that join another business line | A file for each environment, its Entra group and its roles |

[Business lines](business-lines.md) explains what a business line gets, and how to give it other rules and connectors.

To deploy solutions in the new environments, also make [a service connection and a variable
group](solutions.md#a-service-connection-for-each-otap-line) for them. The pull request says which. Then [add the
solution](solutions.md#add-a-solution).

After the environments exist, add the members to the new groups in Microsoft Entra. Until then only administrators can
open them. Everyone who uses an environment in a group needs a [premium
licence](https://learn.microsoft.com/power-platform/admin/managed-environment-licensing).

**Let a business line use the form itself:** see [Who can use the forms](#who-can-use-the-forms).

**Add a stage later:** run the pipeline again with the same name and only the new stage.

**Join a business line or not:** environments in the same group have the same rules and connectors. Make a new business line
when it needs its own.

## Developer environments

An environment with `type: Developer` is meant for one person and does not use the tenant's Dataverse storage. Microsoft
[only allows managed ones](https://learn.microsoft.com/power-platform/important-changes-coming#deprecation-of-unmanaged-developer-environments-and-the-power-apps-developer-plan),
and one for each person.

Create one with the `new-developer-environment` pipeline. It only asks for:

| Field | Meaning |
|---|---|
| Sign-in name | The person who gets the environment, for example `jdoe@contoso.com` |
| Short name | For the web address and the name of the file, for example `jdoe` |

All developer environments share one environment group and its data policy. The group makes them managed, and the pull request
adds it the first time. No Entra group is needed, because the environment belongs to the owner.

If your `configuration/blueprint.yaml` has no part `developer` yet, copy that part and the group `developers` from
[the client template](../../client-template/configuration/blueprint.yaml). To use a group that you already have, change
`environmentGroup` in that part. A data policy with `environmentGroups` in its `scope` also covers environments that join later.

### Name them after their owners

The group can name all its environments. In a new group this comes from the blueprint. For a group that exists, add it to the
file of the group, and take `displayName` out of the files of its environments and out of the part `developer`:

```yaml
    environmentSettings:
      displayName: CON-DEVELOPER-{ownerDisplayName}
```

- **`{ownerDisplayName}`** becomes the name that the owner has in Entra, such as `CON-DEVELOPER-Jane Doe`. The Terraform plan
  shows the result. The table with other environment settings shows the sign-in name in its place.
- **The group decides.** The check stops when the file of an environment has another name.
- **When the name changes in Entra**, or somebody renames the environment in the admin center, the next run of
  `platform-provision` asks for approval to change the name of the environment. The web address stays the same.
- **For developer environments only.** The check refuses `{ownerDisplayName}` for other types, because their owner can be a team.

## Who can use the forms

Each form is a pipeline of its own, so you decide for each of them who can use it. Somebody who fills in a form only opens a pull
request. The people who review it and approve the run decide what happens in the tenant. For somebody outside your team:

1. Give them access to the Azure DevOps project as a **Reader**.
2. Give them **Queue builds** and **Edit queue build configuration** in [the security of that one
   pipeline](https://learn.microsoft.com/azure/devops/pipelines/policies/permissions). Without the second one, they cannot fill in
   text.
3. Do not give them **Contribute** or **Create branch** on the repository. Somebody who can push a branch can [run code with the
   identity of the pipeline](../limitations.md#known-risks).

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
| Connectors that can be used in a group | `policies/advanced-connector-policies/<group>.yaml` |
| HTTP and custom connectors, which an advanced connector policy does not cover | `dlp/policies/<group>.yaml` |
| One connector in one group, for a limited time | A file in `policies/connector-exceptions/`, see [below](#allow-a-connector-for-a-limited-time) |
| Roles of a security group | `configuration/security/role-assignments/<name>.yaml` |
| Members of a security group | Microsoft Entra, not the files |

Both policies apply, and [the strictest one
wins](https://learn.microsoft.com/power-platform/admin/advanced-connector-policies#how-conflicts-are-resolved). So a connector that
the data policy blocks stays blocked, even when the advanced connector policy allows it.
Settings that you started with in one file, such as `configuration/environment-groups.yaml`, stay in that file.

Do not rename a file or change a `key`: Terraform then deletes the old one and creates a new one.

## Allow a connector for a limited time

Add a file in `policies/connector-exceptions/`, such as [the
example](../../examples/contoso/policies/connector-exceptions/EXC-0001-azureblob-poc.yaml):

```yaml
id: EXC-0001
environmentGroup: finance
connector: shared_azureblob
justification: Proof of concept with files in Azure Blob storage
owner: jdoe@contoso.com
expires: '2027-02-10'
```

- **For the whole group.** A connector is allowed in every environment of the group. For a business line, `environmentGroup` is its
  short name, and the exception goes for DEV to PROD.
- **The end date.** After the last day, the daily run of `platform-provision` asks for approval to take the connector out. Until
  somebody approves, it stays allowed. Remove the file after that.
- **How long.** 180 days at most, or `connectorExceptions.maxDays` in `environments/_tenant.yaml`.
- **Optional:** `ticket` and `approvedBy`.

## Create only a group or a policy

Add the file yourself. [`examples/contoso/`](../../examples/contoso) has one of each kind:

- **Security group:** `configuration/security/groups/<name>.yaml`
- **Environment group with settings:** `configuration/environment-groups/<group>.yaml`, together with its **advanced connector
  policy** in `policies/advanced-connector-policies/<group>.yaml`. The check refuses a group without one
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
