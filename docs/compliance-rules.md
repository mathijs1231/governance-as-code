# Compliance rules

`Test-Configuration.ps1` checks these rules in every pull request, before anything reaches the tenant. An error stops the
pipeline. A warning does not.

| Rule | Requirement | Default |
|---|---|---|
| GAC001 | Names of environments, URLs and DLP policies match `naming` in `environments/_tenant.yaml` | Error |
| GAC002 | TEST, ACC and PROD are in an environment group, which makes them Managed Environments | Error |
| GAC003 | No maker roles (Environment Maker, System Customizer, Bot Author) in TEST, ACC and PROD | Error |
| GAC004 | There is a baseline DLP policy that covers all environments and blocks connectors that are not listed. It may leave out [business lines](runbooks/business-lines.md#a-policy-for-the-whole-tenant) if their own data policies or advanced connector policies block those too | Error |
| GAC005 | A DLP exception does not touch the baseline and lasts no longer than `dlp.maxExceptionDays` | Error |
| GAC008 | The solution checker blocks in PROD | Error |
| GAC010 | Environments are limited to a security group | Warning |

Three numbers from the PowerShell version are missing on purpose:

- **GAC006 and GAC007** are about agents. They come back together with agent releases.
- **GAC009** looked for secrets in the files. The schemas now refuse every field they do not know, and none of the known
  fields is meant for a secret.

## Change a rule for one client

Add `policies/compliance/rules.yaml` to the client's repository with only the rules that differ:

```yaml
rules:
  - id: GAC010
    severity: error # error, warning or off
    reason: Every environment holds personal data.
```

Other findings, such as a reference to a file that does not exist, are always errors. An expired exception or sandbox is
always a warning, because an error would stop the daily run that takes the exception out.
