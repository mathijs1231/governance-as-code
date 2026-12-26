# Read and change settings

The `export-settings` pipeline reads the settings of every environment and environment group in the tenant. It only reads,
and opens a pull request with what it found. After that you change settings in the YAML files.

## Read the current settings

In Azure DevOps, open the `export-settings` pipeline and choose **Run pipeline**. The pull request contains:

| Files | Content |
|---|---|
| `inventory/environments/` | One file per environment in the tenant, also for environments that Terraform does not manage |
| `inventory/environment-groups/` | One file per environment group, with its rules |
| `environments/` and `configuration/environment-groups` | The settings that were missing in the files you already have. Values and comments that are there stay the same |

`inventory/` is an overview. A change there does not reach the tenant. In these files:

- `otherSettings` holds what the files of an environment cannot contain. Change that in the admin center.
- `rules` holds the rules of a group that Terraform manages, and `otherRules` the ones that it cannot manage.
- `notRead` names what the pipeline could not read. For *settings in Dataverse*, check that the enterprise application is an
  [application user](https://learn.microsoft.com/power-platform/admin/manage-application-users) with the role System
  Administrator in that environment.

Keys, tokens and passwords are left out. Read the pull request before you merge it, because names and addresses of your
tenant are in it.

**Compare the two.** When the file of an environment and the overview have a different value, somebody changed the tenant by
hand, or the file was never applied. After the merge `platform-provision` applies the value of the file.

**Read the plan too.** The added settings are what the tenant already has, so they should not change a value. The plan can
show an addition for an environment that had no `organizationSettings` in its file yet.

Run the pipeline again whenever you want. Without changes in the tenant, there is no pull request. Turn off *Also add the
settings to the files* when you only want the overview.

## Change a setting of one environment

Edit `environments/<name>.yaml` and open a pull request. Terraform leaves settings alone that are not in the file, with three
exceptions: without `updateCadence`, `administrationMode` and `backgroundOperations` it uses *Moderate*, *off* and *on*.

```yaml
updateCadence: Moderate
administrationMode: false
backgroundOperations: true
generativeAi:
  moveDataAcrossRegions: true
  bingSearch: false
organizationSettings:
  isauditenabled: true
  auditretentionperiodv2: 90
  maxuploadfilesize: 33554432
  aipromptsenabled: true
```

The names under `organizationSettings` are the ones that Dataverse uses.
[The schema](../../configuration/schemas/environment.schema.json) explains every setting and its values, and editors such as
Visual Studio Code show that while you type.

| Settings | Where |
|---|---|
| Update cadence, administration mode, background operations | Top of the file |
| Moving data across regions, Bing search, Microsoft 365 services, flex routing | `generativeAi` |
| Auditing and how long to keep it, plug-in log, upload size, blocked attachments | `organizationSettings` |
| AI prompts, preview models, Copilot in apps, form filling, charts and search with AI | `organizationSettings` |
| Transcripts of Copilot Studio, sharing data with Viva Insights | `organizationSettings` |
| IP firewall and IP address-based cookie binding, only in a Managed Environment | `organizationSettings` |

Try the IP firewall with `enableipbasedfirewallruleinauditmode` first. A wrong range locks everybody out, including the
pipeline if application users are not allowed through.

## Change a setting of an environment group

A rule of a group applies to every environment in it, and locks that setting there. Edit the group in
`configuration/environment-groups.yaml` or `configuration/environment-groups/<group>.yaml`:

```yaml
    managedEnvironment:
      profile: standard
      overrides:
        limitSharingMode: noLimit
        maxLimitUserSharing: -1
    backupRetentionDays: 14
    aiGeneratedDescriptions: false
    generativeAi:
      moveDataAcrossRegions: true
      bingSearch: false
    contentSecurityPolicy:
      modelDrivenApps:
        enabled: true
```

| Rule | Where |
|---|---|
| Sharing of canvas apps, solution checker, usage insights, maker welcome content | The profile in `policies/managed-environment/`, or `overrides` for one group |
| Backup retention, AI-generated descriptions, generative AI, content security policy | The group itself |
| Advanced connector policies | `policies/advanced-connector-policies/<group>.yaml` |
| Transcripts of agents, AI prompts, AI-powered Copilot features, preview AI models, component framework, Viva Insights | `organizationSettings` of each environment, see below |
| All other rules | `otherRules` of the group itself, see below |

When a group sets a rule, remove the same setting from the files of its environments, such as `bingSearch`. The check of the
pull request names them.

**Six rules are set per environment.** Terraform supports these settings for an environment, but not as a rule of a group:

| Rule in the admin center | In `organizationSettings` of the environment |
|---|---|
| Accessing transcripts of agents | `blocktranscriptrecordingforcopilotstudio`, `blockaccesstosessiontranscriptsforcopilotstudio` |
| AI prompts | `aipromptsenabled` |
| AI-powered Copilot features | `powerappsmakerbotenabled` |
| Preview and experimental AI models | `paipreviewscenarioenabled` |
| Power Apps component framework | `iscustomcontrolsincanvasappsenabled` |
| Sharing data with Viva Insights | `enablecopilotstudiosharedatawithvivainsights`, `enablecopilotstudiocrossgeosharedatawithvivainsights` |

So put the setting in the file of every environment in the group. Nothing locks it there: when somebody changes it in the
admin center, the daily run of `platform-provision` asks for approval to correct that. If the group already has such a rule in
the tenant, the rule wins. Remove it in the admin center and run `export-settings` again, which then adds the setting to the
files of the environments.

## The other rules of an environment group

Version 4.3.0 of [Microsoft's provider](https://registry.terraform.io/providers/microsoft/power-platform/latest) can set 16 of
the [28 rules](https://learn.microsoft.com/power-platform/admin/environment-groups-rules): 10 for a group and 6 for each
environment. `platform-provision` sets the other 12 through Microsoft's API, in a step of its own after Terraform. A rule that
Terraform manages is refused in `otherRules`.

```yaml
    otherRules:
      BlockUnmanagedCustomization:
        IsLockdownOfUnmanagedCustomizationEnabled: true
      Sharing (AuthoringBot):
        CanShareWithSecurityGroups: excludeSharingToSecurityGroups
```

The names are the ones that the API uses. Microsoft has no complete list of them, so there are two kinds:

| Rule in the admin center | Name in `otherRules` | Settings |
|---|---|---|
| Unmanaged customizations | `BlockUnmanagedCustomization` | `IsLockdownOfUnmanagedCustomizationEnabled` |
| Sharing agents, Editor permissions | `Sharing (AuthoringBot)` | `CanShareWithSecurityGroups` |
| Sharing agents, Viewer permissions | `Sharing (UsersBot)` | `CanShareWithSecurityGroups`, `MaximumShareLimit` |
| Sharing cloud flows | `Sharing (Flow)` | `CanShareWithSecurityGroups`, `MaximumShareLimit` |
| External models | `CopilotStudioExternalModels` | Read them first |
| Power Apps code apps | `CodeAppsFeature` | Read them first |
| Cost controls, default deployment pipeline, knowledge sources, maker guidelines, release channel, skills | Read them first | Read them first |

**Read them first** means: set the rule once in the admin center, publish it, and run `export-settings`. The pull request then
adds the rule to the file of the group, with the right names and values. After that you change it in the file. This also works
for rules that Microsoft adds later.

`CanShareWithSecurityGroups` is `noLimit`, `excludeSharingToSecurityGroups` or `disableSharing`. A `MaximumShareLimit` of -1
means no limit.

**The plan is in two parts.** Next to the Terraform plan, the run shows *Other group rules to change*, with the current and the
new value. One approval covers both. If somebody changes a rule between the plan and the approval, the pipeline stops.

**Removing a rule** from `otherRules` leaves it in the tenant as it is. Remove it in the admin center too.
