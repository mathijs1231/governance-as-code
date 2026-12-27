# Export and deploy solutions

Solutions hold agents, flows and apps. Two pipelines move them from DEV to production, through the client's repository:

1. You start `export-solutions`. It gets the solutions from DEV, unpacks them and opens a pull request.
2. After the merge, `deploy-solutions` builds them as managed solutions. It deploys them to TEST, then ACC, then PROD, and
   waits for approval before each.

## Before you start

- Every environment must be in the repository, also the DEV environment you export from: with a file in `environments/`, or as
  a stage of a [business line](business-lines.md). `new-environments` adds them. For an environment that already exists, see
  step 9 of [Set up a client](bootstrap.md#9-add-the-rest).
- Create both pipelines, as described in step 7 of [Set up a client](bootstrap.md#7-create-the-pipelines).
- Put the agent and everything it uses in one unmanaged solution in DEV.

## Get solutions from DEV

Open the `export-solutions` pipeline, choose **Run pipeline** and fill in the form:

| Field | Meaning |
|---|---|
| Solutions | The unique names, separated by commas: the **Name** column in the list of solutions, not the display name |
| Environment to export from | Only for a solution that is not in the repository yet, for example `finance-dev`. Leave it as it is for the others |

The pipeline first publishes all customizations in that environment, because an export only contains what is published. The
pull request then contains, for each solution:

| Path | Content |
|---|---|
| `solutions/<name>/src/` | The unpacked solution. The next export replaces it, so make changes in DEV and not here |
| `solutions/<name>/solution.yaml` | The environments for each stage |
| `solutions/<name>/settings/<environment>.json` | Environment variables and connections in that environment |

For a new solution, `solution.yaml` gets the environments of the same set: a solution from `finance-dev` goes to
`finance-test`, `finance-acc` and `finance-prod`, if they exist. Change it if that is not right. Remove a line to skip a stage.

If a solution needs another one, add that one as `dependsOn: [OtherSolution]`. Solutions that are deployed in the same run
are then imported in the right order.

## Fill in the settings

The pull request lists every environment variable and connection reference, with the values you filled in before.
[`examples/contoso/`](../../examples/contoso/solutions/HelpdeskAgent) has an example with a made-up solution.

- **Environment variables:** fill in `Value`. When it is empty, the environment uses the default value. Without a default
  value, the run stops before that stage, because the value from DEV could otherwise end up in production. Do not put
  passwords here. Use an environment variable of the type
  [Secret](https://learn.microsoft.com/power-apps/maker/data-platform/environmentvariables-azure-key-vault-secrets), which
  refers to Azure Key Vault.
- **Connections:** create the connection in the target environment and fill in its ID as `ConnectionId`. Microsoft
  explains [where to find the
  ID](https://learn.microsoft.com/power-platform/alm/conn-ref-env-variables-build-tools#get-the-connection-reference-information).
  Then [share the
  connection](https://learn.microsoft.com/power-apps/maker/data-platform/create-connection-reference#share-connections-with-another-user-so-flows-can-be-enabled)
  with the app registration of the pipelines. When `ConnectionId` is empty, the run gives a warning and goes on, and flows
  that use the connection stay off.

`pr-validate` lists what is still empty.

## Deploy

A merge that changes a solution starts `deploy-solutions` for the solutions in that merge. Approve each stage in the run,
after you have tested the stage before it. When nobody approves TEST or ACC in time, or somebody rejects it, the later
stages do not run.

You can also start the pipeline by hand, with the names of the solutions and the last stage you want. It always deploys
what is on `main`, and always passes through the earlier stages.

For each solution the pipeline:

1. Uses the version from DEV, with the number of the run as the last part. All stages get the same file.
2. Stops if the environment has a newer version, or an unmanaged one.
3. Imports the solution. For an existing solution this is an upgrade, which also removes what is no longer in it.
4. Turns on the flows and publishes the agents.

**Go back to an earlier version:** revert the pull request in Azure Repos and merge that. The old content then gets a new
version number and goes through the same stages.

**When a stage fails:** correct the cause and choose **Rerun failed jobs**. Solutions that were already imported are
skipped. A change in the settings needs a new pull request and a new run.

**Other approvers for production:** create another Azure DevOps environment with its own approval, and put its name in
`prodApprovalEnvironment` in `variables.yml`. Every stage has such a line.

## What you still do by hand

A solution does not contain everything of an agent. After the first deployment to an environment, check [Microsoft's
list](https://learn.microsoft.com/microsoft-copilot-studio/guidance/alm#review-components-that-need-post-deployment-configuration):
sign-in for users, channels such as Teams, sharing, and Application Insights. Import custom connectors before the solution
that uses them.
