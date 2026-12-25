# Read and change settings

The `export-settings` pipeline reads the settings of every environment and environment group in the tenant. It only reads,
and opens a pull request with what it found. After that you change settings in the YAML files.

## Read the current settings

In Azure DevOps, open the `export-settings` pipeline and choose **Run pipeline**. The pull request contains:

| Files | Content |
|---|---|
| `inventory/environments/` | One file per environment in the tenant, also for environments that Terraform does not manage |
| `inventory/environment-groups/` | One file per environment group, with its rules |
| `environments/` | The settings that were missing in the files you already have. Values and comments that are there stay the same |

`inventory/` is an overview. A change there does not reach the tenant. In these files:

- `otherSettings` and `otherRules` hold what Terraform cannot manage. Change that in the admin center.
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

The pipeline does not change the files of a group. If the overview shows something under `rules` that you want to keep and
that is not in your file, add it there.

When a group sets `generativeAi`, remove `bingSearch` and `moveDataAcrossRegions` from the files of its environments. The
check of the pull request names them.

## Rules that stay in the admin center

Version 4.3.0 of [Microsoft's provider](https://registry.terraform.io/providers/microsoft/power-platform/latest) does not
support these rules of an environment group. You find their values under `otherRules`, and you change them by hand:

- **Copilot Studio:** access to transcripts, sharing of agents with editors and with viewers, knowledge sources, external
  models, preview and experimental models, skills, sharing data with Viva Insights
- **AI and cost:** AI prompts, AI-powered Copilot features, cost controls
- **Apps and flows:** sharing of cloud flows, code apps, Power Apps component framework for canvas apps, release channel
- **Solutions and makers:** unmanaged customizations, default deployment pipeline, maker guidelines

Some of these also exist as a setting of a single environment, such as AI prompts and transcripts. Those can be in the file of
that environment, as long as its group has no rule for them.
