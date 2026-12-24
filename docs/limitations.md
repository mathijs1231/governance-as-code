# Limitations

## Not proven yet

Everything in this repository was tested offline, with simulated providers or without a sign-in. These points need a test
tenant:

- **Creating environments from a pipeline.** The provider's
  [documentation for environments](https://registry.terraform.io/providers/microsoft/power-platform/latest/docs/resources/environment)
  says the resource is not supported with a service principal, which is what a pipeline uses. Microsoft's
  [service principal page](https://learn.microsoft.com/en-us/power-platform/admin/powershell-create-service-principal)
  says environment management does work. Test this first. If it fails, an administrator creates the environment and you put
  its ID in `environmentId`, so that Terraform takes it over.
- **Sign-in from Azure DevOps.** The scripts set the variables that the providers and Azure Storage read, but no real token
  has been exchanged.
- **The pipelines.** The tests check their structure, and run the scripts for `new-environments`, for solutions and for the
  state against a local Git repository and a simulated Azure DevOps. Azure DevOps itself has not run them.
- **Exporting and deploying solutions.** The Power Platform CLI has unpacked and packed a small made-up solution with an
  agent, a flow and settings. The sign-in, the export, the import and publishing an agent have not run. Start with a
  solution that you can miss, and compare the first pull request with what is in DEV.
- **A second plan without changes.** The service may return settings in a different form than the files, which would show up
  as a change in every plan. Check this for each part when you add it, and first of all for DLP policies and teams.
- **Teams for Entra groups.** The provider has no resource for them, so the code writes the Dataverse row that
  [Microsoft documents](https://learn.microsoft.com/power-apps/developer/data-platform/aad-group-team).

## Known risks

- **Some files cover the whole tenant.** `configuration/tenant-settings.yaml` and every DLP policy with `AllEnvironments` or
  `ExceptEnvironments` also affect environments that are not in the repository. A baseline that blocks connectors can stop
  existing apps and flows. Add these files last, after you know which connectors are in use.
- **The pipeline identity is powerful.** Microsoft treats it like a Power Platform administrator, and narrower roles are
  [still in preview](https://learn.microsoft.com/en-us/power-platform/admin/programmability-tutorial-rbac-role-assignment).
- **Pull requests use that identity too.** The plan runs with files from the pull request's branch, including the pipeline
  file. Only let people create branches in a client's repository if you would trust them with the tenant.
- **Approval is a setting in Azure DevOps.** Without the approval check on the environment, a merge applies or deploys
  straight away.
- **An export publishes the work of everyone** in the DEV environment, also changes that a maker had not published yet.
- **A run that is cut off while it applies** can create something that the state on the branch `terraform-state` misses. The
  lock then stops later runs until somebody [repairs the state](runbooks/state.md#repair-the-state). Azure Storage does not
  have this problem.
- **AI and data settings follow the service.** Settings such as moving data across regions are not in the YAML files yet, so
  the service decides their value for a new environment.
- **Four tenant settings get a new name in version 5 of the provider.** The code stays on version 4 until that is handled.

## Limits

- **Existing environments** can be taken over with `environmentId`. Existing DLP policies, environment groups and Entra
  groups cannot yet: Terraform would create a second one next to them. For an Entra group, use `mode: reference`.
- **Leaving a group.** Removing `environmentGroup` from a file does not take the environment out of its group. Do that in
  the admin center.
- **Removing an advanced connector policy.** Microsoft keeps the last policy active on the environments of the group. Remove
  it from each environment in the admin center.
- **Solutions with canvas apps** have not been tried. Microsoft recommends a newer source format for them, which these
  pipelines do not use yet.
- **Several commits in one merge.** `deploy-solutions` looks at the last commit on `main`. After a rebase merge of more
  commits, start it by hand with the names of the solutions. The other merge types are fine.
- **Roles have to exist.** Copilot Studio adds roles such as Bot Author when it is first used in an environment. Assigning
  one before that fails.

## Not built yet

- Everything under *Not carried over yet* in [What changed from the PowerShell version](from-powershell.md)
- Automatic tests for this repository. Run the local validation before you merge a change
