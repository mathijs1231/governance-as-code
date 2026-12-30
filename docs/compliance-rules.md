# Compliance rules

`Test-Configuration.ps1` checks these rules in every pull request, before anything reaches the tenant. An error stops the
pipeline. A warning does not.

| Rule | Requirement | Default |
|---|---|---|
| GAC001 | Names of environments, URLs and data policies match `naming` in `environments/_tenant.yaml` | Error |
| GAC002 | Every environment is in an environment group, which gives it its rules and connectors and makes it a Managed Environment | Error |
| GAC003 | No maker roles (Environment Maker, System Customizer, Bot Author) in TEST, ACC and PROD | Error |
| GAC005 | An [exception for a connector](runbooks/environments.md#allow-a-connector-for-a-limited-time) lasts no longer than `connectorExceptions.maxDays` in `environments/_tenant.yaml`, and is not for a connector in `neverAllowConnectors` | Error |
| GAC008 | The solution checker blocks in the group of a PROD environment | Error |
| GAC010 | Environments are limited to a security group | Warning |
| GAC011 | Every environment group has an advanced connector policy | Error |

Four numbers are missing on purpose:

- **GAC004** asked for a data policy for the whole tenant that blocks connectors. Every environment group now has an advanced
  connector policy for that, which GAC011 checks.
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
