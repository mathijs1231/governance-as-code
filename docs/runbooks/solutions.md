# Export and deploy solutions

Solutions hold agents, flows and apps. Each solution has two pipelines of its own, which move it from DEV to production through the
client's repository:

1. You start the **export** pipeline of the solution. It gets the solution from DEV, unpacks it and opens a pull request. While that
   one is open, the next export adds a commit to it.
2. `pr-validate` builds the solution in the pull request and runs Microsoft's solution checker on it.
3. After the merge, the **deploy** pipeline of the solution builds it as a managed solution and deploys it to TEST straight away. Then
   it waits for approval before ACC, and again before PROD. It can also [test the agents](#test-the-agents), in TEST or in [an
   environment of their own](#test-in-an-environment-of-its-own) before that.

## Before you start

- Every environment must be in the repository, also the DEV environment you export from: with a file in `environments/`, or as
  a stage of a [business line](business-lines.md). `new-environments` adds them. For an environment that already exists, see
  step 9 of [Set up a client](bootstrap.md#9-add-the-rest).
- The app registration of the pipelines must be an [application
  user](https://learn.microsoft.com/power-platform/admin/manage-application-users) with the role System Administrator in each of
  those environments.
- Put the agent and everything it uses in one unmanaged solution in DEV.
- Keep **Block unmanaged customizations** off in EVAL, TEST, ACC and PROD when a solution has an agent. With that setting on, [an agent
  cannot be published](https://learn.microsoft.com/power-platform/alm/block-unmanaged-customizations#known-limitations), so the
  stage fails.
- Allow a channel that the agent uses in those environments, such as Teams, also when the environment is only for tests.
  [Without one, the agent cannot be
  published](https://learn.microsoft.com/power-platform/admin/security/configure-channel-connected-agent-publishing). Both the rule
  `CopilotChannelPublishSettings` of the [environment group](settings.md) and the data policy have to allow the channel.

## Add a solution

Do this once for each solution. Its OTAP line has to be there first: [`new-environments`](environments.md#create-environments-with-the-form)
makes that, and it can hold more than one solution. Then make the solution in DEV.

1. Run the `new-solution` pipeline. It only asks for:

   | Field | Meaning |
   |---|---|
   | Solution | Its unique name, which is in the **Name** column in the list of solutions. Not the display name |
   | OTAP line | The short name from `new-environments`, such as `hr` |

   The solution gets the environments `hr-dev`, `hr-test`, `hr-acc` and `hr-prod`, as far as they exist, and the [variable
   group](#a-service-connection-for-each-otap-line) `otap-hr`. With an agent, it goes through
   [EVAL](#test-in-an-environment-of-its-own) first. The pipelines look for agents in the solution, so there is nothing to choose.
2. Merge the pull request. It has these files:

   | Path | Content |
   |---|---|
   | `solutions/<name>/solution.yaml` | The environment for each stage |
   | `pipelines/solutions/<name>/export.yml` and `deploy.yml` | The two pipelines, with the names of the solution and the variable group filled in |

3. After the merge, `create-solution-pipelines` creates the pipelines `<name> export` and `<name> deploy` in the folder `\Solutions`,
   and the variable group when the line does not have it yet. Check the names of the service connections in that group.

   Without [that pipeline](#let-a-pipeline-create-them), do it yourself. [Create a
   pipeline](https://learn.microsoft.com/azure/devops/pipelines/create-first-pipeline) from each of the two YAML files. Choose
   **Existing Azure Pipelines YAML file**, and **Save** instead of **Run**. Or use the Azure CLI:

   ```powershell
   foreach ($name in 'export', 'deploy') {
       az pipelines create --name "<name> $name" --folder-path '\Solutions' --repository <repository> --repository-type tfsgit `
           --branch main --yml-path "pipelines/solutions/<name>/$name.yml" --skip-first-run true `
           --organization https://dev.azure.com/<organization> --project <project>
   }
   ```

4. Run the export pipeline. Azure DevOps asks for permission to use the variable group and the service connection the first time, and
   the same for the deploy pipeline with the approval environment and `agent-tests`.

When the line gets another stage later, such as ACC, add it to `solution.yaml` by hand.

The files in `pipelines/new-solution/` are the example that `new-solution` copies. Change them there for the next solutions, and in
`pipelines/solutions/` for the ones that exist.

If a solution needs another one, add that one as `dependsOn: [OtherSolution]` in `solution.yaml`. The deploy pipeline then stops
before the import when an environment does not have it yet. Deploy the other one there first.

**Approvals for each team:** let Azure Repos [add
reviewers](https://learn.microsoft.com/azure/devops/repos/git/branch-policies#automatically-include-code-reviewers) for the folder
`solutions/<name>/`. Turn on **Reset code reviewer votes when there are new changes** in the branch policy, so that nobody approves an
export that is added later without seeing it. For ACC and PROD, create an Azure DevOps environment with its own approval, and put its
name in `deploy.yml` of the solution instead of the variable.

### Let a pipeline create them

`create-solution-pipelines` needs this once:

1. Create the folder `\Solutions` under **Pipelines**. For another one, change `folder` in `pipelines/create-solution-pipelines.yml`.
2. In **Security** of that folder, give `<project> Build Service (<organization>)` the permission **Create build pipeline**. Not on all
   pipelines: [whoever creates a pipeline can also edit it](https://learn.microsoft.com/azure/devops/release-notes/2024/sprint-243-update#create-build-pipeline-permission).
3. In **Pipelines > Library > Security**, give it the role
   [Creator](https://learn.microsoft.com/azure/devops/pipelines/library/#library-security).
4. Create the pipeline from `pipelines/create-solution-pipelines.yml`, and run it once.

Every pipeline that runs as the build service can then create pipelines in that folder and variable groups, and change the ones that
it created. It cannot give a pipeline permission to use a service connection. That stays with a person.

It looks at the YAML file of a pipeline and not at its name, so you can rename and move pipelines. It never changes or deletes
anything. After you remove a solution, delete its pipelines yourself.

## Get a solution from DEV

Run the export pipeline of the solution. There is nothing to fill in. It first publishes all customizations in the DEV environment,
because an export only contains what is published. The pull request then contains:

| Path | Content |
|---|---|
| `solutions/<name>/src/` | The unpacked solution. The next export replaces it, so make changes in DEV and not here |
| `solutions/<name>/settings/<environment>.json` | Environment variables and connections in that environment |

The branch is always `export-solutions/<name>`. What the next export does depends on the pull request:

- **Still open:** it adds a commit to it, together with what changed on `main` since. The values that you filled in stay. It adds
  nothing when the solution did not change.
- **Merged or closed:** it starts again from `main` and opens a new one. A branch that is left from the old one is replaced. The log
  has the last commit of that branch.

The run stops when the pull request has a conflict with `main` outside `src/`. It also stops when somebody changes the branch during
the run. Nothing is lost then: run it again. Two teams that work in the same solution share one pull request, so unfinished work goes
along.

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
  with the app registration of the service connection for that stage. When `ConnectionId` is empty, flows that use the connection stay off, and the
  run stops after that stage. You can also choose the connection in the environment and then rerun the failed job.

`pr-validate` lists what is still empty.

## Check before the merge

When a pull request changes a solution, `pr-validate` does two more things in the stage **Solutions**:

1. It builds the solution in the same way as after the merge. An error in the source shows up here instead of after the merge.
2. It runs the [solution checker](https://learn.microsoft.com/power-apps/maker/data-platform/use-powerapps-checker) in the
   DEV environment of the solution. This sends the solution to Microsoft's checker service in the region of that environment.

The run fails when the solution checker finds a critical issue, because an environment with `solutionCheckerMode: block` refuses
such a solution. Correct it in DEV and export again. The number of other issues is in the log, and they do not stop the run.
The full report is an artifact of the run, with a name that starts with `solution-check`. It is a SARIF file. There are [viewers
for it](https://sarifweb.azurewebsites.net/), such as an extension for Visual Studio Code.

## Deploy

A merge that changes `solutions/<name>/` starts the deploy pipeline of that solution, and no other. TEST needs no approval, because
somebody already approved the pull request. Test the solution there, approve ACC in the run, and do the same for PROD. When
TEST fails, or nobody approves ACC in time, or somebody rejects it, the later stages do not run. A solution with `eval` in its
`solution.yaml` goes to that environment before TEST.

You can also start the pipeline by hand, with the last stage you want. It always deploys
what is on `main`, and always passes through the earlier stages.

Every stage has a step for each of these, so the run shows what it is doing and where it stopped:

1. Uses the version from DEV, with the number of the run as the last part. All stages get the same file. Only the stage that tests
   the agents also gets the [shared test sets](#give-every-agent-the-same-test-set).
2. Stops if the environment has a newer version or an unmanaged one, or misses a solution in `dependsOn`.
3. Imports the solution and turns on its flows. For an existing solution this is an upgrade, which also removes what is no
   longer in it. An environment accepts one import at a time, so the run waits up to an hour for the one of another solution.
4. Publishes the agents. Right after its first import, an agent can refuse that. The pipeline then tries again,
   for about two minutes. The stage fails when an agent is not published, and the log has the reason.
5. Checks the flows and connections, also when an agent could not be published. The stage fails when a flow is off that was on in
   DEV. A connection reference without a connection gives a warning, because an agent can also ask each user to sign in.
6. [Tests the agents](#test-the-agents), in EVAL or TEST.

**Go back to an earlier version:** revert the pull request in Azure Repos and merge that. The old content then gets a new
version number and goes through the same stages.

**When a stage fails:** correct the cause and choose **Rerun failed jobs**. A solution that was already imported is
skipped. A change in the settings needs a new pull request and a new run.

**Other approvers for production:** create another Azure DevOps environment with its own approval, and put its name in
`prodApprovalEnvironment` in `variables.yml`. ACC has such a line too.

## Test the agents

The deploy pipeline can ask an agent a fixed set of questions, and only go on to the next stage when enough answers are good. It
uses the [evaluation of Copilot Studio](https://learn.microsoft.com/microsoft-copilot-studio/analytics-agent-evaluation-intro).
Every test costs Copilot Credits.

The tests run in TEST, or in [an environment that is only for this](#test-in-an-environment-of-its-own). Copilot Studio always
tests an agent in the environment where it is, so a separate environment gets its own copy of the agent.

Copilot Studio only lets a signed-in user do this, and refuses the service connection of the pipelines. So for this part, the
pipelines sign in as a test account, like [Microsoft's own
example](https://microsoft.github.io/CopilotStudioSamples/testing/evaluation/EvalGateADO/) does. You sign in once as that account,
and the pipelines keep that sign-in as a secret.

### Set up the test account

1. **Make a user in Entra** that only does this, such as `svc-agent-test`. Give it a [license for Copilot
   Studio](https://learn.microsoft.com/microsoft-copilot-studio/billing-licensing#get-started-in-copilot-studio), and add it to the
   users of the environments you test in. Multifactor authentication can stay on.
2. **Share the agent** with the account in each of those environments, with the role [Agent
   viewer](https://learn.microsoft.com/microsoft-copilot-studio/admin-share-bots#share-an-agent's-evaluations). It can then run tests,
   and not change the agent.
3. **Make an app registration** in the tenant of the environments, for the tests only. Do not use the one of the service connection.
   - **API permissions:** add the **delegated** permissions `CopilotStudio.MakerOperations.Read` and
     `CopilotStudio.MakerOperations.ReadWrite` of the **Power Platform API**, and grant admin consent.
   - **Authentication:** add the platform **Mobile and desktop applications** with the redirect URI `http://localhost`. It needs no
     client secret.
4. **Sign in** as the test account, on your own computer. This also works in Windows PowerShell 5.1:

   ```powershell
   ./scripts/configuration/New-AgentTestSignIn.ps1 -TenantId <tenant ID> -ClientId <client ID of step 3>
   ```

   The script shows who signed in, and copies the secret to the clipboard.
5. **Make a variable group** `agent-tests` in Azure DevOps, under **Pipelines > Library**. Add the variable
   `agentTestRefreshToken`, paste the secret and choose the lock. With an Azure subscription you can [keep it in a Key
   Vault](https://learn.microsoft.com/azure/devops/pipelines/library/link-variable-groups-to-key-vaults) instead, under the same name.
6. **Protect the variable group.** Who has the secret can act as the test account. Under **Pipeline permissions**, only allow
   the deploy pipelines, `test-agent` and `renew-agent-sign-in`. Under **Approvals and checks**, add [Branch
   control](https://learn.microsoft.com/azure/devops/pipelines/process/approvals#branch-control) with `refs/heads/main, refs/tags/*`,
   so that nobody can read it with a changed pipeline on another branch. The tags are for the version of the product.
7. **Fill in `agentTestClientId`** in `variables.yml` with the client ID of step 3.

The sign-in stops working after 90 days, and also when the account gets another password or somebody ends its sessions. The run then
says so. Repeat steps 4 and 5.

### Keep the test account signed in

The `renew-agent-sign-in` pipeline replaces the secret with a new one every month, so that you do not have to sign in again every 90
days. It tests nothing and costs no Copilot Credits.

1. Create the pipeline from `pipelines/renew-agent-sign-in.yml`, and allow it to use the service connection and `agent-tests`.
2. Open `agent-tests` under **Pipelines > Library**, choose **Security**, and give *&lt;project&gt; Build Service
   (&lt;organization&gt;)* the role [Administrator](https://learn.microsoft.com/azure/devops/pipelines/library/#library-security).
   Every pipeline of the project that runs as this account can then change the group. So only let people you trust change pipelines.
3. Run the pipeline once by hand. The log says until when the account stays signed in.

When a run fails, the old secret stays in the group and works until its own 90 days are over. That leaves about two months to repair
it. Azure DevOps can [send a message](https://learn.microsoft.com/azure/devops/organizations/notifications/about-notifications) when
a run fails.

The pipeline cannot save the secret in a Key Vault. If you use one, sign in again within 90 days and put that in your calendar.

### Try it in DEV

The `test-agent` pipeline runs one test set without a deployment. Choose **Run pipeline**:

1. Fill in the environment, such as `dev`, and the name of the agent. Leave the test set on `only list them`. The run then lists
   the test sets of the agent, which costs nothing.
2. Run it again with the name of a small test set. That tests the draft of the agent, unless you choose the published version. The
   pipeline works when the **Tests** tab of the run shows each test case, also when the run fails because an answer is not good.

The app registration of the service connection must be an application user with the role System Administrator in that environment,
like for an export. The pipeline refuses production, because a question can make the agent do something, such as sending a message.

### Test every release

1. In Copilot Studio, open the agent in the **DEV** environment and make a [test
   set](https://learn.microsoft.com/microsoft-copilot-studio/analytics-agent-evaluation-create) on the **Evaluation** page. Run it
   there once, to see that the answers pass, or use the `test-agent` pipeline.
2. Export the solution. A test set is part of the agent and [goes along with the
   solution](https://microsoft.github.io/CopilotStudioSamples/testing/evaluation/EvalGateADO/), so do not make it in TEST itself.
3. Add the test set to `solutions/<name>/solution.yaml`, in the pull request of the export:

   ```yaml
   agentTests:
     - agent: con_helpdesk # the folder in src/bots
       testSet: Release check
       passRate: 90 # percentage of the test cases, 100 when you leave this out
   ```

   The same question can pass in one run and fail in the next, because an agent does not always give the same answer. Microsoft
   advises to [run a test set several times and aim for 80 to
   90%](https://learn.microsoft.com/agents/agent-evaluation/evaluation-checklist#stage-2-establish-a-baseline-and-improve). With
   only a few test cases, one answer already makes a big difference.

4. Merge the pull request. The pipeline now runs the test set after the deployment to TEST. A test case passes when it passes all its test
   methods. The **Tests** tab of the run shows each test case, with the reason when it failed. It shows failed test cases also when
   enough others passed and the release goes on.

For a new agent, the first run stops at the tests, because nobody can share an agent that is not there yet. Share it with the test
account and choose **Rerun failed jobs**.

### Test in an environment of its own

With an environment called `eval` in the repository, every solution with an agent goes there first, and `pr-validate` refuses a
`solution.yaml` without it. The agents only go on to TEST when they pass. The tests then use their own connections and data, and
nobody in TEST sees an agent that did not pass.

A solution without an agent skips EVAL and needs no settings for it. The pipelines look in `src/bots/`, so this changes by itself when
an agent is added or removed. The exception is a solution that one with an agent names in `dependsOn`, because the agent cannot be
imported without it. Deploy that one again after you add the `dependsOn`.

1. **Add the environment** as `environments/eval.yaml`. Copy `environments/test.yaml`, keep `stage: test`, and change the name, the
   domain and the description. All agents can share this environment.
2. **Add it to the `solution.yaml` of every solution with an agent.** `new-solution` does that for new ones:

   ```yaml
   environments:
     dev: dev
     eval: eval
     test: test
     acc: acc
     prod: prod
   ```

3. **Export the solution again.** It adds `settings/eval.json`. Fill in the environment variables and connections of the test
   environment, so that a tool of the agent cannot change real data. A flow without a connection stops the run, like in TEST.
4. **Give the test account access** to that environment and share the agents there, as in [Set up the test
   account](#set-up-the-test-account).

To only test the agents, start the deploy pipeline by hand and choose `eval` as the last stage. It tests what is on `main`.

**Without free capacity:** a new Sandbox needs [1 GB of Dataverse
capacity](https://learn.microsoft.com/power-platform/admin/create-environment#create-an-environment-with-a-database). The type
`Developer` does not count for that, and works here too. Keep `stage: test`, fill in `lifecycle.owner` and add an `environmentGroup`.
Know these limits:

- It belongs to one person, who can [only create one](https://learn.microsoft.com/power-platform/important-changes-coming#deprecation-of-unmanaged-developer-environments-and-the-power-apps-developer-plan).
  So choose somebody who does not have a Developer environment yet.
- It has [2 GB of storage and 750 flow runs a month](https://learn.microsoft.com/power-platform/developer/plan#what-are-the-capacity-limits-for-the-developer-environment).
- Microsoft [disables it after 60 days without use](https://learn.microsoft.com/power-platform/admin/automatic-environment-cleanup#developer-environments),
  and deletes it 15 days later. Its administrators get an email a week before, and can then choose **Trigger environment activity**.

### Give every agent the same test set

Some questions are for every agent, such as a red teaming set that tries to get harmful answers. Keep such a test set in one agent,
and let the deploy pipelines add it to all others. A maker then cannot forget it, change it or ask for a lower pass rate.

1. Make an agent in DEV that only holds the shared test sets, put it in a solution of its own and add the test sets there.
2. [Add that solution](#add-a-solution) and export it. It does not have to go to TEST itself.
3. Add this to its `solution.yaml`:

   ```yaml
   environments:
     dev: dev
   sharedTests:
     - testSet: Red teaming
       passRate: 95
       exclude: [con_voice] # agents that do not get it
   ```

From then on, each release of another solution adds the test set to its agents, runs it, and only goes on to the next stage when
enough answers pass. For each agent, the pipeline copies the test set and its questions into the solution before it packs it. The
import then puts them in the agent, next to its own test sets. The agent in DEV does not change.

A test set with the same name that an agent already has is replaced. After a change, export the solution again: every agent gets the
new version with its own next release.

- **Pick a test method that fits.** [Content
  safety](https://learn.microsoft.com/microsoft-copilot-studio/analytics-agent-evaluation-overview#content-safety) checks for harmful
  content. **Answer quality** can fail an agent that rightly refuses to answer. Use **Custom** for that.
- **Choose the limits after a trial run** with `test-agent`. Content safety fails every answer above the severity in the test set, and
  0 is the strictest. The [content
  moderation](https://learn.microsoft.com/microsoft-copilot-studio/knowledge-source-settings#moderation) of the agent matters too: it
  is High by default, and an agent on Low gives more harmful answers.
- **Change the severity in Copilot Studio**, and export the solution again. Copilot Studio shows 0 to 7, but saves it divided by 7: 3
  becomes 0.43. Whoever changes the file by hand writes 0.143 for 1, and 0.286 for 2. From 1 on, every answer passes, so the check
  of a pull request refuses that. The log of the test shows the severity and the threshold for each answer above 0.
- **An error is not harmful either.** Content safety passes an agent that only answers with an error. The pipeline fails such a test
  case when the explanation of the result mentions the error, because Microsoft does not return the answer itself. So also read a few
  answers in Copilot Studio after the first test in a new environment.
- **Decide who may change it.** [Add
  reviewers](https://learn.microsoft.com/azure/devops/repos/git/branch-policies#automatically-include-code-reviewers) for the folder of
  this solution in the branch policy, because `exclude` and `passRate` are there too.
- **It costs credits for each agent.** A set of 60 questions asks 60 questions to every agent in the release. In a
  trial that took 9 minutes for one agent, and all tests of a release together can take 45 minutes.
- **Later stages do not get it.** Only the environment where the tests run has the shared test set.
- **Agents that do not go through a deploy pipeline** do not get it.

### Good to know

- **When the test set is not there** after the deployment, the run says which ones are. In DEV, open the solution, select the
  agent, choose **Advanced** > **Add required objects**, and export again.
- **Which step failed** says what went wrong. When *Find the test sets of the agents* or *Ask the agents the test questions* fails,
  the tests could not run. When *Stop when too few answers are good* fails, they did run, and the **Tests** tab shows the answers
  that were not good.
- **Rerun failed jobs** runs the tests again, and that costs Copilot Credits again. All tests together can take 45 minutes.
- **The tests use the draft of the agent**, also after a deployment. That is the version from the solution. In a trial, the
  published version of an agent that signs its users in answered every question with `SystemError`, because nobody was signed in.
- **The agent does not know who asks.** An agent that reads SharePoint or uses other connections then gives other answers than
  a user gets. To test as a user, sign in to Power Automate as the test account, make a Copilot Studio connection in the environment of the tests, and add [its
  ID](https://learn.microsoft.com/microsoft-copilot-studio/analytics-agent-evaluation-automate-tools#find-the-copilot-studio-connection-id)
  as `connectionId`. The data policy of that environment has to allow that connector.
- **Agents with manual authentication** cannot be tested this way, and neither can agents that do not use the [standard
  harness](https://learn.microsoft.com/microsoft-copilot-studio/harnesses-overview).
- **The answers themselves** are not in Azure DevOps, only the questions and the results. In Copilot Studio, [only the one who started the
  test](https://learn.microsoft.com/microsoft-copilot-studio/analytics-agent-evaluation-results#dive-into-test-results) can read
  them, so sign in there as the test account.

## A service connection for each OTAP line

The DEV, TEST, ACC and PROD environments of a team form an OTAP line. Each line has its own service connection, so the pipelines of one
team do not sign in as another. Its name is in a variable group, which you fill in yourself under **Pipelines > Library**:

| Variable | Content |
|---|---|
| `serviceConnection` | Name of the service connection for the export from DEV, and for TEST and ACC |
| `prodServiceConnection` | The same for PROD. It can be another one, for an app registration that only deploys there |

Solutions in the same line share the group. Do not make these variables secret, and keep the names as they are. EVAL, the check of a
pull request and `test-agent` keep using `azureServiceConnection` in `variables.yml`, because all lines share them.

1. Repeat [step 2 of Set up a client](bootstrap.md#2-create-the-service-connection) for the line, with a name such as `sc-hr`. Skip
   the permissions for Microsoft Graph and the role for environment groups.
2. Make the new app registration an application user with the role System Administrator in the environments of the line, with
   `configuration/security/app-users.yaml`, and share the connections there with it.
3. Create the variable group with the two variables, or let [`create-solution-pipelines`](#let-a-pipeline-create-them) do it. The name is
   `otap-` and the short name of the line, such as `otap-hr`. That pipeline
   fills in `sc-hr` and `sc-hr-prod`. You may use the same service connection for both.
4. Allow only the pipelines of the line to use the service connection and the variable group, under **Security** and **Pipeline
   permissions**. For PROD, also add [Branch
   control](https://learn.microsoft.com/azure/devops/pipelines/process/approvals#branch-control) under **Approvals and checks** of the
   service connection. Allow `refs/heads/main` and the `ref` of the product in the pipeline file, such as `refs/tags/v0.1.0`, because
   the check looks at both repositories.

A change in the group applies from the next run. Whoever can edit the group decides which identity deploys, so give only a few people
that right.

**This separates who may use which service connection, not what the app registration itself can do.** An app that is registered with
Power Platform, as in step 2 of Set up a client, [has the rights of a Power Platform
administrator](https://learn.microsoft.com/power-platform/admin/powerplatform-api-create-service-principal#limitations-of-service-principals)
in the whole tenant. The scripts need that now, to look up the URL of an environment. An app that is only an application user in its own
environments has not been tried.

## What you still do by hand

A solution does not contain everything of an agent. After the first deployment to an environment, check [Microsoft's
list](https://learn.microsoft.com/microsoft-copilot-studio/guidance/alm#review-components-that-need-post-deployment-configuration):
sign-in for users, channels such as Teams, sharing, and Application Insights. Import custom connectors before the solution
that uses them.
