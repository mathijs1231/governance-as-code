# Set up a client

Do this once per client, and in a test tenant first. The steps follow Microsoft's documentation but have not been run end to
end yet, so correct them here when something differs.

You need a Power Platform administrator, someone who can create app registrations in Microsoft Entra, an Azure subscription in
the client's tenant and an Azure DevOps project.

## 1. Create the client's repository

Create a **private** repository in Azure Repos and copy the contents of [`client-template/`](../../client-template) into it.
Never put a client's settings in the product repository, which is public.

## 2. Create the service connection

1. In Azure DevOps, create an **Azure Resource Manager** service connection with
   [workload identity federation](https://learn.microsoft.com/en-us/azure/devops/pipelines/library/connect-to-azure). Call it
   `governance-as-code`. Choose a resource group, which can be a new and empty one, so that the identity gets no rights on the
   rest of the subscription. Do not grant access to all pipelines.
2. Give its app registration the
   [API permissions the provider needs](https://registry.terraform.io/providers/microsoft/power-platform/latest/docs/guides/app_registration).
3. For Entra groups and personal sandboxes, also give it the Microsoft Graph application permissions `Group.Create` and
   `User.Read.All`. You can leave this out until you add those files.
4. As a Power Platform administrator, register the app registration with Power Platform:

   ```powershell
   pac auth create
   pac admin application register --application-id <application (client) ID>
   ```

This gives the identity administrator rights in Power Platform. See [Limitations](../limitations.md).

## 3. Decide where the state is kept

Terraform remembers in a state file what it created. By default the pipelines keep it on the branch `terraform-state` of the
client's repository, and you do not have to create anything.

Everyone who can read the repository can then read the state. If that is a problem, keep it in Azure Storage instead.
[Where Terraform keeps its state](state.md) compares the two and has the commands.

## 4. Create the approval

**Do this before the first pipeline run.** Azure DevOps creates a missing environment by itself, without an approval, and the
Apply stage would then run straight away.

1. Under **Pipelines > Environments**, create `governance-as-code`.
2. Under **Approvals and checks**, add **Approvals** and choose who may approve.

## 5. Connect the product

1. Create a **GitHub** service connection called `github`. The pipelines use it to read this repository.
2. In every file in `pipelines/`, set `ref` to the product version you want.

## 6. Fill in the settings

1. In `variables.yml`, set the names from steps 2 to 4.
2. In `environments/_tenant.yaml`, set the defaults, the allowed regions and the naming rules. Use the kind of region that the
   tenant offers when you create an environment in the Power Platform admin center:
   - **A macro region**, for a tenant without
     [Advanced Data Residency](https://learn.microsoft.com/power-platform/admin/macro-regions#datacenter-region-selection-eligibility-criteria):
     `eu-efta`, `europe-uk`, `emea`, `north-america`, `the-americas` or `asia-pacific`. Microsoft chooses the datacenter.
     Only `eu-efta` stays inside the EU Data Boundary.
   - **A datacenter region**, such as `europe`, for a tenant that has it.
3. In `environments/dev.yaml`, set the name, URL and security group of a **new** sandbox.
4. In `dlp/policies/sandbox-baseline.yaml`, set the connectors and the URL patterns of your custom connectors.
5. In `configuration/blueprint.yaml` and `policies/managed-environment/`, set the names, connectors and settings that new
   environments start with. You can do this later, but before you use the `new-environments` pipeline.
6. Check the files with the product's script:

   ```powershell
   ./scripts/validation/Test-Configuration.ps1 -ConfigurationRoot <path to the client's repository>
   ```

## 7. Create the pipelines

1. Create `pr-validate`, `platform-provision` and `new-environments` from the files in `pipelines/`. Allow each of them to use
   the service connections and the environment when Azure DevOps asks.
2. Give *&lt;project&gt; Build Service* these permissions on the client's repository: **Contribute**, **Create branch** and
   **Contribute to pull requests**. `platform-provision` needs them to save the state, and `new-environments` to open a pull
   request. Microsoft explains
   [where to set them](https://learn.microsoft.com/en-us/azure/devops/pipelines/scripts/git-commands#grant-permissions-to-the-build-service).
   Do not give it permission to bypass policies.
3. In the branch policies of `main`, require a pull request with a reviewer and add `pr-validate` as
   [build validation](https://learn.microsoft.com/en-us/azure/devops/repos/git/branch-policies#build-validation).

## 8. Test the first change

1. Open a pull request. The plan should show one environment and one DLP policy to add, and nothing to change or delete.
2. Merge it, read the plan again in `platform-provision` and approve.
3. Check the environment and the policy in the Power Platform admin center.
4. Run `platform-provision` once more. The plan should show no changes, and the Apply stage should be skipped.

If step 2 fails while creating the environment, read the first point in [Limitations](../limitations.md).

## 9. Add the rest

For new environments, use the `new-environments` pipeline. Start with only DEV, and see
[Create and change environments](environments.md).

For everything else, copy the files you need from [`examples/contoso/`](../../examples/contoso) and change the values. Add one part per pull
request, in this order, and repeat step 8.4 after each part:

1. **Entra groups:** `configuration/security/groups.yaml`.
2. **Environment groups:** `configuration/environment-groups.yaml` and `policies/`. Add `environmentGroup` to the
   environments that belong in them. This makes them Managed Environments. Everyone who runs an app there needs a
   [premium licence](https://learn.microsoft.com/power-platform/admin/managed-environment-licensing), and from February
   2027 Microsoft blocks users without one.
3. **Environments:** one file each. For an environment that already exists, add its ID as `environmentId`. The plan must
   then say *import*, not *create*. If it wants to delete and recreate the environment, the file differs from the tenant in a
   setting that cannot change, such as the region. Correct the file. In a tenant with macro regions, an environment that
   already exists still needs its datacenter region, such as `region: europe`. Add that region to `allowedRegions` too.
4. **Access:** `role-assignments.yaml` and `app-users.yaml` in `configuration/security/`.
5. **DLP policies for single environments:** `dlp/`, without the baseline.
6. **The whole tenant:** `configuration/tenant-settings.yaml` and `dlp/policies/tenant-baseline.yaml`. These also affect
   environments that are not in the repository. First check which connectors are in use.
