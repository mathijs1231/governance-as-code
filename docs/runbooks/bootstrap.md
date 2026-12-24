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
   `governance-as-code`. Do not grant access to all pipelines.
2. Give its app registration the
   [API permissions the provider needs](https://registry.terraform.io/providers/microsoft/power-platform/latest/docs/guides/app_registration).
3. As a Power Platform administrator, register the app registration with Power Platform:

   ```powershell
   pac auth create
   pac admin application register --application-id <application (client) ID>
   ```

This gives the identity administrator rights in Power Platform. See [Limitations](../limitations.md).

## 3. Create the state storage

Sign in with `az login` and use your own names. The account name must be unique in Azure.

```powershell
$group = 'rg-governance-as-code'
$account = 'stcontosogovernance'
az group create --name $group --location westeurope
az storage account create --name $account --resource-group $group --sku Standard_ZRS `
    --allow-blob-public-access false --allow-shared-key-access false --min-tls-version TLS1_2
az storage account blob-service-properties update --account-name $account --resource-group $group `
    --enable-versioning true --enable-delete-retention true --delete-retention-days 30
az storage container-rm create --name tfstate --storage-account $account --resource-group $group

$scope = az storage account show --name $account --resource-group $group --query id --output tsv
az role assignment create --assignee <application (client) ID> --role 'Storage Blob Data Contributor' `
    --scope "$scope/blobServices/default/containers/tfstate"
```

Give nobody else access to the container, except the people who have to repair the state.

## 4. Create the approval

**Do this before the first pipeline run.** Azure DevOps creates a missing environment by itself, without an approval, and the
Apply stage would then run straight away.

1. Under **Pipelines > Environments**, create `governance-as-code`.
2. Under **Approvals and checks**, add **Approvals** and choose who may approve.

## 5. Connect the product

1. Create a **GitHub** service connection called `github`. The pipelines use it to read this repository.
2. In both files in `pipelines/`, set `ref` to the product version you want.

## 6. Fill in the settings

1. In `variables.yml`, set the names from steps 2 to 4.
2. In `environments/dev.yaml`, set the name, URL and security group of a **new** sandbox.
3. In `dlp/sandbox-baseline.yaml`, set the connectors and the URL patterns of your custom connectors.
4. Check the files with the product's script:

   ```powershell
   ./scripts/validation/Test-Configuration.ps1 -ConfigurationRoot <path to the client's repository>
   ```

## 7. Create the pipelines

1. Create `pr-validate` and `platform-provision` from the files in `pipelines/`. Allow each of them to use the service
   connections and the environment when Azure DevOps asks.
2. In the branch policies of `main`, require a pull request with a reviewer and add `pr-validate` as
   [build validation](https://learn.microsoft.com/en-us/azure/devops/repos/git/branch-policies#build-validation).

## 8. Test the first change

1. Open a pull request. The plan should show one environment and one DLP policy to add, and nothing to change or delete.
2. Merge it, read the plan again in `platform-provision` and approve.
3. Check the environment and the policy in the Power Platform admin center.
4. Run `platform-provision` once more. The plan should show no changes, and the Apply stage should be skipped.

If step 2 fails while creating the environment, read the first point in [Limitations](../limitations.md).
