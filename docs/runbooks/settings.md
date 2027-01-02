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
| `policies/advanced-connector-policies/` | The connector policy of a group that is in your files, when it has none there yet |

For an environment of a [business line](business-lines.md), `file` in the overview names the file of the business line. The pipeline
adds nothing to that file, because it only holds what is different from the standard.

`inventory/` is an overview. A change there does not reach the tenant. In these files:

- `otherSettings` holds what Terraform does not support. The parts `dataverse` and `dataverseSettingList` can go in
  [a profile](#the-other-settings-of-an-environment). `managedEnvironment` belongs to the environment group.
- `otherRules` holds the rules of a group that Terraform does not support. They go in the file of the group with the same name.
- `notRead` names what the pipeline could not read. For *settings in Dataverse*, check that the enterprise application is an
  [application user](https://learn.microsoft.com/power-platform/admin/manage-application-users) with the role System
  Administrator in that environment.

Keys, tokens and passwords are left out. Read the pull request before you merge it, because names and addresses of your
tenant are in it.

**Compare the two.** When the file of an environment and the overview have a different value, somebody changed the tenant by
hand, or the file was never applied. After the merge `platform-provision` applies the value of the file.

**Read the plan too.** The added settings are what the tenant already has, so they should not change a value. The plan can
show an addition for an environment that had no `organizationSettings` in its file yet. A `-` in front of a rule of a group means
that Terraform removes it, because it is in the tenant and not in your files. The pull request names the rules that the pipeline
could not add.

Run the pipeline again whenever you want. Without changes in the tenant, there is no pull request. Turn off *Also add the
settings to the files* when you only want the overview.

## Change a setting of one environment

To change it for all environments of a group, see
[Set a setting once for all environments of a group](#set-a-setting-once-for-all-environments-of-a-group).

Edit `environments/<name>.yaml` and open a pull request. For an environment of a business line, put the setting under
`environmentSettings` in [its file](business-lines.md#say-what-is-different). Terraform leaves settings alone that are not in the file, except that
without `updateCadence`, `administrationMode` and `backgroundOperations` it uses *Moderate*, *off* and *on*.

**In an environment group**, Microsoft refuses a change to a setting that a rule of the group locks, even when the value is the
same. Terraform then has to leave out all settings that go together with it. When the group decides about AI prompts, for
example, that also goes for `appcopilotenabled`. `platform-provision` sets those in a step of its own after Terraform, and the
run shows them as *Other environment settings to change*. You do not have to do anything for this. When something else changes in
that environment, the Terraform plan shows them as *(known after apply)*, which means that Terraform does not send them.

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

When the group has `generativeAi`, the group decides and the pipeline does not use `generativeAi` in the file of the environment.
Microsoft then refuses every change to these settings, also to `microsoft365Services` and `flexRouting`, which have no group rule.
Those two keep the value that they have in the tenant. You can turn off
[flex routing for the whole organization](https://learn.microsoft.com/copilot/manage/copilot-flex-routing#configure-flex-routing).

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
| All other settings of Dataverse | A profile, see [below](#the-other-settings-of-an-environment) |

Try the IP firewall with `enableipbasedfirewallruleinauditmode` first. A wrong range locks everybody out, including the
pipeline if application users are not allowed through.

## The other settings of an environment

Dataverse has a few hundred more settings, such as autosave, session timeout and the number of rows in an Excel export.
Microsoft's Terraform provider does not support those. You put them in a profile, which any number of environments can use:

```yaml
# policies/environment-settings/standard.yaml
description: Dataverse settings of every environment
dataverse:
  isautosaveenabled: true
  sessiontimeoutenabled: true
  sessiontimeoutinmins: 480
dataverseSettingList:
  NewLookOptOut: 'true'
```

```yaml
# environments/<name>.yaml
otherSettings:
  profile: standard
  overrides: # only when this environment differs
    dataverse:
      sessiontimeoutinmins: 60
```

- **New environments.** Put `otherSettings` with the profile in every stage of `configuration/blueprint.yaml`.
- **Names and values** are the ones under `otherSettings` in `inventory/environments/`, so you can copy both parts from there.
  Values in `dataverseSettingList` are always text, so keep the quotes. Microsoft describes the names of the first part in
  [its reference](https://learn.microsoft.com/power-apps/developer/data-platform/reference/entities/organization).
- **Leave out** what cannot be changed or only fits one environment, such as `name` and `initialversion`. The check of the pull
  request names those, and the settings that have a place of their own.
- **A change in the profile** reaches every environment that uses it. The run shows it under *Other environment settings to
  change*, and one approval covers everything.
- **A new environment** gets the settings right after Terraform creates it. The plan cannot show them one by one yet. The log of
  the apply names the ones that were different.
- **When Microsoft refuses a setting,** the others are still set. The run then fails and names it. Take it out of the profile.
- **A setting that the environment group locks** is left to the group.
- **Removing a setting** from the profile leaves it in the tenant as it is.

## Change a setting of an environment group

A rule of a group applies to every environment in it, and locks that setting there. Edit the group in
`configuration/environment-groups.yaml` or `configuration/environment-groups/<group>.yaml`. For the group of a business line, put the
rule under `groupRules` in [its file](business-lines.md#say-what-is-different).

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
| All other rules | `otherRules` of the group itself, see below |

When a group sets a rule, remove the same setting from the files of its environments, such as `bingSearch` or
`aipromptsenabled`. The check of the pull request names them.

If the apply stops with *You can't change these settings because this environment is part of a group*, the group has a rule in the
tenant that is not in your files. Run `export-settings` to add it.

## Set a setting once for all environments of a group

Many settings have no group rule, such as auditing, upload size and Copilot in apps. Put those under `environmentSettings` in the
file of the group, and every environment in it gets them:

```yaml
    environmentSettings:
      updateCadence: Moderate
      organizationSettings:
        isauditenabled: true
        auditretentionperiodv2: 90
      otherSettings:
        profile: standard
        overrides:
          dataverse:
            sessiontimeoutinmins: 60
```

- **The format** is the one of a file in `environments/`. You can use `updateCadence`, `administrationMode`, `backgroundOperations`,
  `organizationSettings` and `otherSettings`. For `generativeAi`, the group has a rule of its own. A group for developer
  environments can also have a `displayName`, see [Name them after their owners](environments.md#name-them-after-their-owners).
- **The group decides.** Take the setting out of the files of the environments. The check warns when a file repeats the value, and
  stops when a file has another value. An environment that needs another value needs another group.
- **What the group does not set** stays in the file of the environment, or in the profile.
- **New environments** in the group get the settings too. Take them out of the stage in `configuration/blueprint.yaml`.
- **It does not lock the setting.** An administrator of the environment can still change it in the admin center. The next run of
  `platform-provision` shows the difference and sets it back. When there is a group rule for the setting, use that instead.
- **A plan with many environments** shows the change for each of them. One approval covers everything.

## The other rules of an environment group

Version 4.3.0 of [Microsoft's provider](https://registry.terraform.io/providers/microsoft/power-platform/latest) supports 10 of
the [rules](https://learn.microsoft.com/power-platform/admin/environment-groups-rules). `platform-provision` sets the others
through Microsoft's API, in a step of its own after Terraform:

```yaml
    otherRules:
      CopilotTranscripts:
        BlockTranscriptRecordingForCopilotStudio: true
      BlockUnmanagedCustomization:
        IsLockdownOfUnmanagedCustomizationEnabled: false # true also stops the deploy pipelines from publishing agents
      Sharing (AuthoringBot):
        CanShareWithSecurityGroups: excludeSharingToSecurityGroups
```

The names are the ones that the API uses. Microsoft has no complete list of them, so there are two kinds:

| Rule in the admin center | Name in `otherRules` | Settings |
|---|---|---|
| Accessing transcripts of agents | `CopilotTranscripts` | `BlockTranscriptRecordingForCopilotStudio`, `BlockAccessToSessionTranscriptsForCopilotStudio` |
| AI prompts | `CopilotEnablePrompts` | `AiPromptsEnabled` |
| AI-powered Copilot features | `CopilotFeaturesForMakers` | `PowerAppsMakerBotEnabled` |
| Preview and experimental AI models | `AIBuilder` | `PaiPreviewScenarioEnabled` |
| Power Apps component framework | `CanvasAppsCodeComponents` | `IsCustomControlsInCanvasAppsEnabled` |
| Unmanaged customizations | `BlockUnmanagedCustomization` | `IsLockdownOfUnmanagedCustomizationEnabled` |
| Agent access channels | `CopilotChannelPublishSettings` | `AllowAgentPublishToTeams` and one for each other channel. Name them all |
| Sharing agents, Editor permissions | `Sharing (AuthoringBot)` | `CanShareWithSecurityGroups` |
| Sharing agents, Viewer permissions | `Sharing (UsersBot)` | `CanShareWithSecurityGroups`, `MaximumShareLimit` |
| Sharing cloud flows | `Sharing (Flow)` | `CanShareWithSecurityGroups`, `MaximumShareLimit` |
| External models | `CopilotStudioExternalModels` | `CopilotStudio_ExternalModels` |
| Power Apps code apps | `CodeAppsFeature` | `PowerApps_AllowCodeApps` |
| Sharing data with Viva Insights | `CopilotVivaInsightsIntegration` | `EnableCopilotStudioShareDataWithVivaInsights`, `EnableCopilotStudioCrossGeoShareDataWithVivaInsights` |
| Cost controls | `CostControlsDrawFromTenantCreditPool` | `DrawFromTenantCreditPool` |
| Release channel | `ReleaseChannel` | `ReleaseChannel` |
| Knowledge sources | `KnowledgeSourcesControlSettings` | `CopilotStudio_KnowledgeSources`, which holds lists. Read it first |
| Skills | `CopilotStudioSkillsControlSettings` | `CopilotStudio_Skills`, which holds a list. Read it first |
| Default deployment pipeline, maker guidelines and all other rules | Read them first | Read them first |

**Read them first** means: set the rule once in the admin center, publish it, and run `export-settings`. The pull request then
adds the rule to the file of the group, with the right names and values. After that you change it in the file. This also works
for rules that Microsoft adds later.

`CanShareWithSecurityGroups` is `noLimit`, `excludeSharingToSecurityGroups` or `disableSharing`. A `MaximumShareLimit` of -1
means no limit.

**The plan has more than one part.** Next to the Terraform plan, the run shows *Other group rules to change*, with the current
and the new value. One approval covers everything. If somebody changes a rule between the plan and the approval, the pipeline
stops.

**Removing a rule** from `otherRules` leaves it in the tenant as it is. Remove it in the admin center too.
