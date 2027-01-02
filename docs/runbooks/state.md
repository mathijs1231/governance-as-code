# Where Terraform keeps its state

Terraform records what it created in a state file: the environments, groups and policies with their IDs and settings. Every
pipeline run starts on a clean machine, so the file has to be kept somewhere. Without it, Terraform would try to create
everything again.

Choose the place with `stateStore` in the client's `variables.yml`:

| | `Repository` (default) | `AzureStorage` |
|---|---|---|
| Place | The branch `terraform-state` of the client's repository | A storage account in the client's Azure subscription |
| To set up | Nothing, apart from the permissions in [Set up a client](bootstrap.md) | [Create the storage](#use-azure-storage) |
| Who can read it | Everyone who can read the repository | Only who you give access |
| Older versions | All of them, as commits | For as long as you set |
| Run that is cut off while it applies | The state misses what that run did, see [Repair the state](#repair-the-state) | Terraform saves the state while it works |

The state holds no passwords. It does hold names, IDs and settings of the tenant, and for personal sandboxes what Entra knows
about the owner, such as an email address and phone number. The published plans contain the same data. Use `AzureStorage` when
people can read the repository who should not see that.

## The branch

`platform-provision` creates the branch the first time it applies something. It holds `terraform.tfstate`, and
`locked-by.txt` while a run changes the tenant. Other runs wait up to five minutes for the lock and then stop. The run saves the
state and removes the lock in a step of its own, also when applying the plan failed halfway.

- Never merge the branch, and never delete it.
- Keep the repository private, and do not copy this branch to another repository.
- Do not edit the state by hand, except to repair it.

## Repair the state

A run that is cut off, or that cannot save the state, leaves the lock in place. Other runs then stop with *The state is locked
by run …*.

1. Open the link in that message. If the run is still busy, wait for it.
2. Get the branch in a separate folder:

   ```powershell
   git clone --single-branch --branch terraform-state <address of the repository> state
   cd state
   ```

3. If the run has an artifact `evidence` with a file `terraform.tfstate`, copy that file over the one in this folder.
4. Remove the lock:

   ```powershell
   git rm locked-by.txt
   git add --all
   git commit -m "Repair the state"
   git push
   ```

5. Start `platform-provision` and read the plan before you approve. If step 3 did not apply, the plan can propose to create
   things that the run already made. For an environment, put its ID in `environmentId`, so that Terraform takes it over.
   Delete anything else that is there twice in the admin center or in Entra before you approve.

To go back to an older version, use the same folder: find the commit with `git log` and run
`git checkout <commit> -- terraform.tfstate` before you commit and push.

## Keep an environment after a failed run

When a run creates an environment and then fails on one of its settings, Terraform marks the environment as *tainted* in the
state. The next plan wants to delete it and make a new one, and the pipeline stops with *The plan deletes 1 resource(s)*. To keep
the environment:

1. Solve the cause of the error first.
2. Get the branch as in step 2 of [Repair the state](#repair-the-state), while no run is busy.
3. In `terraform.tfstate`, find the resource `powerplatform_environment` and in it the instance with the name of the environment in
   `index_key`. Remove only the line `"status": "tainted",` from that instance.
4. Commit and push, and run `platform-provision`. The plan should no longer delete anything.

With `AzureStorage`, run `terraform untaint 'powerplatform_environment.nonproduction["<name>"]'` in the folder `terraform` instead.

## Use Azure Storage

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

Then set `stateStore: AzureStorage` and the names of the account and container in `variables.yml`. Give nobody else access to
the container, except the people who have to repair the state.

If Terraform already created something, move the state first, while no run is busy. Give yourself the same role, clone the
branch as in [Repair the state](#repair-the-state) and upload the file:

```powershell
az storage blob upload --auth-mode login --account-name $account --container-name tfstate `
    --name governance-as-code.tfstate --file terraform.tfstate
```

The next plan should show no changes. If it wants to create everything again, do not approve it: the file is not in the right
place.
