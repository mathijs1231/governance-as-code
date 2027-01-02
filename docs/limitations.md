# Limitations

## Not proven yet

In a test tenant, `platform-provision` has created a developer environment, its environment group with rules and a data policy,
with the state on the branch `terraform-state`. It has also set the settings of that environment, and a second plan showed no
changes. The provider's documentation says that a service principal cannot create environments, but this worked.
`export-settings` has read the environments and environment groups of that tenant. Everything else was only tested offline, with
simulated providers or without a sign-in:

- **Other environments.** Sandbox and Production environments, and taking over an existing one with `environmentId`.
- **Entra groups, roles, application users, audit settings and tenant settings.**
- **Business lines.** The tests check the combined files, and that they are the same as files made in the old way.
- **`new-environments` and `new-developer-environment`.** The tests check the structure of the pipelines, and run their scripts
  against a local Git repository and a simulated Azure DevOps.
- **Changing group rules in `otherRules`.** Comparing them with the tenant works. The requests for a change follow Microsoft's documentation, and the tests run them against a simulated
  tenant. Microsoft does not document the names of the rules. They come from a test tenant,
  [a request for the Terraform provider](https://github.com/microsoft/terraform-provider-power-platform/issues/1360) and
  [a blog post about the sharing rules](https://www.mattcollinsjones.co.uk/single-post/power-platform-admin-v2-create-rule-set-explained).
- **Environment settings that Terraform leaves out.** The requests follow
  [Microsoft's documentation](https://learn.microsoft.com/power-apps/developer/data-platform/webapi/reference/savesettingvalue),
  and the tests run them against a simulated tenant.
- **Changing flex routing or Microsoft 365 services when the group decides about moving data across regions.** Comparing them is
  tested against a simulated tenant. For a change, Microsoft may still refuse the value that the group locks. The run then names
  the setting. A new environment gets the defaults of the tenant, so there is only a change when your files differ from those.
- **Developer environments with the name of their owner.** `{ownerDisplayName}` is tested with a simulated Entra.
- **Advanced connector policies,** exceptions for a connector, and the ids of the HTTP connectors in a data policy. Those ids come from Microsoft's PowerShell
  module and the tests of the Terraform provider.
- **State in Azure Storage.**
- **A second plan without changes.** This works for the parts above. For the others, the service may return settings in a
  different form than the files, which would show up as a change in every plan. Check this for each part when you add it.
- **Teams for Entra groups.** The provider has no resource for them, so the code writes the Dataverse row that
  [Microsoft documents](https://learn.microsoft.com/power-apps/developer/data-platform/aad-group-team).
- **Exporting and deploying solutions.** The Power Platform CLI has unpacked and packed a small made-up solution with an
  agent, a flow and settings. The sign-in, the export, the solution checker and the import worked in a trial. An agent
  could not be published right after its first import there, and could after the second one. The pipeline now tries again, but
  that has not run yet. Neither has opening a pull request with an export, or adding the next export to it.
  Start with a solution that you can miss, and compare the first pull request with what is in DEV.
- **Names of service connections in a variable group.** Microsoft [does this
  too](https://learn.microsoft.com/entra/identity-platform/deploy-web-app-authentication-pipeline#add-a-variable-group), but no
  export or deployment has run with it yet. Creating that group and the pipelines of a solution has not run either.
- **Testing agents.** Copilot Studio refused the service connection in a trial, because only a signed-in user can test an agent.
  Signing in as a user worked in a trial of `test-agent` and `renew-agent-sign-in`, also in an [environment of its
  own](runbooks/solutions.md#test-in-an-environment-of-its-own). After a deployment, the test there got only errors from the published
  version of the agent. It now uses the draft, and that got real answers. Copying a [shared test
  set](runbooks/solutions.md#give-every-agent-the-same-test-set) into another agent has not run yet: the Power Platform CLI packs it,
  and Microsoft does not describe adding one this way. Microsoft does not describe either how a file holds the severity of content
  safety. That comes from a trial, where 0 stayed 0, and both 1 and 2 became 7.

## Known risks

- **Tenant settings cover the whole tenant.** `configuration/tenant-settings.yaml` also affects environments that are not in the
  repository. Add this file last.
- **The pipeline identity is powerful.** Microsoft treats it like a Power Platform administrator, and narrower roles are
  [still in preview](https://learn.microsoft.com/en-us/power-platform/admin/programmability-tutorial-rbac-role-assignment).
- **Pull requests use that identity too.** The plan runs with files from the pull request's branch, including the pipeline
  file. Only let people create branches in a client's repository if you would trust them with the tenant.
- **Approval is a setting in Azure DevOps.** Without the approval check on the environment, a merge applies or deploys
  straight away. Solutions always go to TEST without an approval.
- **An export publishes the work of everyone** in the DEV environment, also changes that a maker had not published yet.
- **A run that is cut off while it applies** can create something that the state on the branch `terraform-state` misses. The
  lock then stops later runs until somebody [repairs the state](runbooks/state.md#repair-the-state). Azure Storage does not
  have this problem.
- **The service decides about settings that are not in the files.** For a new environment that includes the AI settings, such
  as moving data across regions.
- **Four tenant settings get a new name in version 5 of the provider.** The code stays on version 4 until that is handled.

## Limits

- **A data policy cannot block connectors that are not listed.** Microsoft puts [connectors that cannot be
  blocked](https://learn.microsoft.com/power-platform/admin/dlp-connector-classification#default-data-group-for-new-connectors) in
  another group, and the Terraform provider stops because the plan did not have them there. The advanced connector policy of the
  environment group blocks them instead.
- **Environments that are not in the repository** get no policies from it. There is no data policy for the whole tenant.
- **One set of rules and connectors for DEV to PROD.** Both belong to the environment group, and a business line has one.
- **Existing environments** can be taken over with `environmentId`. Existing data policies, environment groups and Entra
  groups cannot yet: Terraform would create a second one next to them. For an Entra group, use `mode: reference`.
- **Some group rules have to be set by hand once.** Microsoft has no list of the names, so for
  [a few of them](runbooks/settings.md#the-other-rules-of-an-environment-group) `export-settings` has to read them first.
- **Leaving a group.** Removing `environmentGroup` from a file does not take the environment out of its group. Do that in
  the admin center.
- **Removing an advanced connector policy.** Microsoft keeps the last policy active on the environments of the group. Remove
  it from each environment in the admin center.
- **Solutions with canvas apps** have not been tried. Microsoft recommends a newer source format for them, which these
  pipelines do not use yet.
- **Roles have to exist.** Copilot Studio adds roles such as Bot Author when it is first used in an environment. Assigning
  one before that fails.
- **Copilot Studio features that only a data policy covers,** such as event triggers and Application Insights. The blueprint of the
  client template does not block them. Channels, skills and chat without signing in have [their own rules of the environment
  group](runbooks/settings.md#the-other-rules-of-an-environment-group).

## Not built yet

- Everything under *Not carried over yet* in [What changed from the PowerShell version](from-powershell.md)
- Automatic tests for this repository. Run the local validation before you merge a change
