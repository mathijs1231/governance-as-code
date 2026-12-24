# Limitations

## Not proven yet

Everything in this repository was tested offline, with a simulated provider or without a sign-in. These points need a test
tenant:

- **Creating environments from a pipeline.** The provider's
  [documentation for environments](https://registry.terraform.io/providers/microsoft/power-platform/latest/docs/resources/environment)
  says the resource is not supported with a service principal, which is what a pipeline uses. Microsoft's
  [service principal page](https://learn.microsoft.com/en-us/power-platform/admin/powershell-create-service-principal)
  says environment management does work. Test this first. If it fails, environments have to be created another way and then
  imported.
- **Sign-in from Azure DevOps.** The scripts set the variables that the provider and the state storage read, but no real
  token has been exchanged.
- **The pipelines.** The tests check their structure. Azure DevOps has not run them.
- **DLP policies after the first apply.** A second plan should show no changes. Until that is seen, the service may return
  connectors or defaults in a different form, which would show up as a change in every plan.

## Known risks

- **The pipeline identity is powerful.** Microsoft treats it like a Power Platform administrator, and narrower roles are
  [still in preview](https://learn.microsoft.com/en-us/power-platform/admin/programmability-tutorial-rbac-role-assignment).
- **Pull requests use that identity too.** The plan runs with files from the pull request's branch, including the pipeline
  file. Only let people create branches in a client's repository if you would trust them with the tenant.
- **Approval is a setting in Azure DevOps.** Without the approval check on the environment, a merge applies straight away.
- **AI and data settings follow the service.** Settings such as moving data across regions are not in the YAML files yet, so
  the service decides their value for a new environment.

## Not built yet

- Tenant settings, environment groups, Managed Environments and Advanced Connector Policies
- Security roles, application users and security groups
- DLP rules for HTTP connectors, single actions and endpoints, and exceptions that expire
- Scheduled drift detection. A manual run of `platform-provision` shows drift in its plan
- Solution releases, agent publishing, conversation tests and rollback
- Self-service sandboxes
- Import of existing environments and policies. Do not add an existing environment to the YAML files, because Terraform
  would try to create a second one
- Automatic tests for this repository. Run the local validation before you merge a change
