# Set up a client

Do this once per client, and in a test tenant first. Most of this has been run in a test tenant with one developer
environment, but not the GitHub connection of step 5 and the branch policies of step 7. Correct the steps when something differs.

You need a Power Platform administrator, someone who can create app registrations in Microsoft Entra and give admin consent, and
an Azure DevOps project. An Azure subscription is not needed, unless you keep the state in Azure Storage.

## 1. Create the client's repository

Create a **private** repository in Azure Repos and copy the contents of [`client-template/`](../../client-template) into it.
Never put a client's settings in the product repository, which is public.

## 2. Create the service connection

The pipelines sign in as an app registration in the client's tenant, without a secret. The Azure DevOps organization may belong to
another tenant.

1. **In the client's tenant**, open the [Entra admin center](https://entra.microsoft.com) and create an app registration called
   `governance-as-code`, for accounts in this directory only. Note its application (client) ID and the directory (tenant) ID.
2. **In Azure DevOps**, create an **Azure Resource Manager** service connection of the type *App registration or managed
   identity (manual)* with *Workload identity federation*. Call it `governance-as-code` and do not grant access to all pipelines.
   - Scope level: **Management Group**, with the tenant ID as its ID. This way the client needs no Azure subscription.
   - Choose **Keep as draft** and note the issuer and the subject identifier.
3. **Back in the app registration**, open **Certificates & secrets > Federated credentials** and add a credential of the type
   *Other issuer* with those two values.
4. **In Azure DevOps**, open the draft and choose **Finish setup**, then **Save without verification**. The verification looks for
   access to Azure, which this app does not have.
5. Give the app these Microsoft Graph permissions. Choose **Application permissions**, not delegated ones, and grant admin
   consent.
   - `Group.Create` and `GroupMember.Read.All` for Entra groups. The second one is for the check that there is no group with the
     same name yet.
   - `User.Read.All` for developer environments, to find the owner and their name.

   The provider's guide also lists Power Platform permissions. Those are for [apps that act for a signed-in
   user](https://learn.microsoft.com/power-platform/admin/programmability-authentication-v2), which the pipelines do not.
6. As a Power Platform administrator of the client's tenant, register the app with Power Platform. Check that `pac auth who`
   shows the right tenant before you continue.

   ```powershell
   pac auth create
   pac auth who
   pac admin application register --application-id <application (client) ID>
   ```

7. For environment groups, also give it the role
   [Power Platform contributor](https://learn.microsoft.com/power-platform/admin/programmability-tutorial-rbac-role-assignment).
   The object ID is the one under **Enterprise applications**. The one under **App registrations** is refused with error 400.

   ```powershell
   pac authorization create-role-assignment --role-definition-id ff954d61-a89a-4fbe-ace9-01c367b89f87 --principal-type ApplicationUser --principal-object-id <object ID> --scope /tenants/<tenant ID>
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
2. Under **Approvals and checks**, add **Approvals** and choose an Azure DevOps group with at least two people. [One approval from the
   group](https://learn.microsoft.com/azure/devops/pipelines/process/approvals#approvals) is enough, so the work does not wait for one
   person.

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
3. In `environments/dev.yaml`, set the name, URL and security group of a **new** sandbox. It needs 1 GB of free Dataverse
   storage. A [developer environment](environments.md#developer-environments) does not. The sandbox is in the group of
   `configuration/environment-groups/sandbox.yaml`, which makes it a Managed Environment. Everyone who runs an app there needs a
   [premium licence](https://learn.microsoft.com/power-platform/admin/managed-environment-licensing).
4. In `policies/advanced-connector-policies/sandbox.yaml`, set the connectors that can be used. In
   `dlp/policies/sandbox.yaml`, set the URL patterns of your custom connectors. That file also blocks HTTP.
5. In `configuration/blueprint.yaml` and `policies/managed-environment/`, set the names, connectors and settings that every
   [business line](business-lines.md) gets. You can do this later, but before you add the first one.
6. Check the files with the product's script:

   ```powershell
   ./scripts/validation/Test-Configuration.ps1 -ConfigurationRoot <path to the client's repository>
   ```

## 7. Create the pipelines

1. Create `pr-validate`, `platform-provision`, `new-environments`, `new-developer-environment`, `export-settings`,
   `new-solution` and `test-agent` from the files in `pipelines/`. Allow each of them to use the service connections and the
   environment when Azure DevOps asks. You can leave the last two out until you have a solution to move. Each solution then gets
   [two pipelines of its own](solutions.md#add-a-solution), and `create-solution-pipelines` [can create
   those](solutions.md#let-a-pipeline-create-them). `renew-agent-sign-in` comes later, when you [test agents](solutions.md#keep-the-test-account-signed-in).
2. Give *&lt;project&gt; Build Service* these permissions on the client's repository: **Contribute**, **Create branch** and
   **Contribute to pull requests**. `platform-provision` needs them to save the state, and the pipelines
   that start with `new-` or `export-` to open a pull request. Microsoft explains
   [where to set them](https://learn.microsoft.com/en-us/azure/devops/pipelines/scripts/git-commands#grant-permissions-to-the-build-service).
   Do not give it permission to bypass policies.
3. In the branch policies of `main`, require a pull request with a reviewer and add `pr-validate` as
   [build validation](https://learn.microsoft.com/en-us/azure/devops/repos/git/branch-policies#build-validation) with the policy
   requirement **Required**. Otherwise somebody can merge files that the check refuses.

## 8. Test the first change

1. Open a pull request. The plan should show an environment, its group with rules, and a data policy to add, and nothing to change or
   delete.
2. Merge it, read the plan again in `platform-provision` and approve.
3. Check the environment, the rules of its group and the data policy in the Power Platform admin center.
4. Run `platform-provision` once more. The plan should show no changes, and the Apply stage should be skipped.

If step 2 fails while creating the environment, read the first point in [Limitations](../limitations.md).

## 9. Add the rest

For a business line, use the `new-environments` pipeline. Start with only DEV, and see [Business lines](business-lines.md).

To see which settings the tenant has now, run `export-settings`. See [Read and change settings](settings.md).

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
5. **Data policies:** `dlp/`.
6. **Solutions:** see [Export and deploy solutions](solutions.md).
7. **The whole tenant:** `configuration/tenant-settings.yaml`. These settings also affect environments that are not in the
   repository. Start with who can create environments. Everybody with the right licence can, [unless you limit
   it](https://learn.microsoft.com/power-platform/admin/control-environment-creation), and such an environment has no group, rules
   or policies:

   ```yaml
   settings:
     disableEnvironmentCreationByNonAdminUsers: true
     disableTrialEnvironmentCreationByNonAdminUsers: true
     powerPlatform:
       governance:
         disableDeveloperEnvironmentCreationByNonAdminUsers: true
   ```

   Two kinds of environments still appear outside the repository: the ones that administrators make, and the [personal environments
   that Microsoft makes](https://learn.microsoft.com/power-platform/admin/default-environment-routing-copilot-managed-runtime) for
   apps with Copilot Managed Runtime.
