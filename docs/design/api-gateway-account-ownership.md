# API Gateway Account Ownership

**Last Updated Date**: 2026-12-10

## Summary

The API Gateway CloudWatch logging role and the `aws_api_gateway_account` setting are shared by every REST API in one AWS account and region. A single account-level provisioning step owns them. Regional clusters consume the prerequisite and do not create, update, or delete either resource.

## Context

Each regional cluster has its own Terraform state, while AWS stores only one API Gateway `cloudwatchRoleArn` per account and region. The platform API and RHOBS gateway both use that account-level setting, but their access-log destinations remain separate.

When each regional-cluster state managed the setting, applies could overwrite one another. The AWS provider's delete operation also clears the shared setting without checking which role ARN is currently configured. Destroying one cluster could therefore disable API Gateway access logging for every REST API in the account and region.

## Decision

An account-level provisioning step owns the logging role and account setting. It must establish this prerequisite before regional clusters are deployed. The regional-cluster API Gateway module only reads the role by the configured name for an advisory diagnostic; it has no account-level resource or role resource to manage.

Each regional cluster continues to create and destroy its own API Gateway, stage, CloudWatch log group, and KMS key. The platform API and RHOBS gateway retain their per-cluster log destinations.

```mermaid
graph TD
    subgraph account["One AWS account and region"]
        OWNER["Account-level provisioning<br/>owns logging role and account setting"]
        SETTING["cloudwatchRoleArn<br/>shared by REST APIs"]
        RC1["Regional cluster A<br/>API stages and log destinations"]
        RC2["Regional cluster B<br/>API stages and log destinations"]
        OWNER --> SETTING
        RC1 -.->|"uses account setting"| SETTING
        RC2 -.->|"uses account setting"| SETTING
    end
```

## Diagnostic scope

The module's `check "api_gateway_account_logging_role"` is advisory. It looks up the role by name and checks whether the trust-policy text mentions `apigateway.amazonaws.com`. It does not read the account's `cloudwatchRoleArn`, evaluate the trust policy's effective permissions, confirm the managed policy attachment, or verify log delivery.

A clean plan means that a role with the configured name was found and its trust-policy text mentions API Gateway. It does not prove that the account setting is configured or that logs are reaching their destinations.

## Security

The shared role uses the AWS-managed `AmazonAPIGatewayPushToCloudWatchLogs` policy, which includes log read and write actions on all resources. This permission scope is unchanged from the per-cluster roles it replaces. The role's trust policy should allow API Gateway to assume it; the account-level provisioning step is responsible for establishing that configuration.

Per-cluster log groups and KMS keys remain separate. This change does not assess whether other principals can read those logs; that depends on the applicable IAM and KMS policies.

## Consequences

### Positive

- One account-level owner controls the setting shared by all REST APIs in an account and region.
- Regional-cluster apply and destroy cannot overwrite or clear that setting or delete its role.
- Per-cluster API Gateway log destinations remain independent.

### Trade-offs

- Account setup must provision the logging role and setting before a regional cluster enables execution logging.
- A missing or misconfigured prerequisite can prevent API Gateway execution logging from working; the module's check is advisory and does not verify live log delivery.
- The account-level logging role outlives any one regional cluster and must be protected by the account-level lifecycle controls.

## Related

- [Infrastructure Logging](infrastructure-logging.md) — CloudWatch log groups, encryption, and access
