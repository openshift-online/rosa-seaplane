# API Gateway Module

Creates an API Gateway REST API with VPC Link integration to an internal ALB.

This creates the Internal ALB directly in Terraform, instead of relying on `Ingress` in EKS, in order to be able to set up the API Gateway integrations during the Terraform step.

The TargetGroup ARN needs to be available to the ArgoCD's Platform API helm chart, for it to create a `TargetGroupBinding` pointing at the ALB, in order to register the backend pod IPs with the target group.

## Architecture

```
Client (awscurl with SigV4)
    │
    ▼
API Gateway (AWS_IAM auth)
    │
    ▼ /{proxy+} ANY
    │
VPC Link v2
    │
    ▼
Internal ALB (:80)
    │
    ▼
Target Group (IP type, empty)
    │
    ▼ (populated by TargetGroupBinding)
    │
Backend Pods (:8000)
```

## Account-Level Access Logging (prerequisite)

API Gateway will not deliver stage access logs until the account-level settings name an
IAM role it can assume. AWS stores that setting **once per AWS account and region**,
shared by every REST API in the account — including the separate RHOBS gateway.

This module does **not** manage it. The role and the account setting are provisioned once
per AWS account and region, outside this repository, with a lifetime longer than any
regional cluster. Provision the account-level role and setting before creating a
regional cluster.

```mermaid
graph LR
    ENV["This module (per cluster)<br/>REST API, stage, VPC Link, ALB,<br/>access log group, KMS key"]
    SHARED["Account-level prerequisite<br/>logging IAM role +<br/>aws_api_gateway_account"]

    ENV -->|"requires; access logs are delivered<br/>only while this is in place"| SHARED
```

The prerequisite is mandatory: the stage enables execution logging, which API Gateway
rejects while the account has no logging role. This module does not check whether the
account-level role or setting is configured; provision them before the first cluster.

## Connecting the Backend

After Terraform creates the infrastructure, deploy a `TargetGroupBinding` in Kubernetes
to register pod IPs with the target group:

```yaml
apiVersion: elbv2.k8s.aws/v1beta1
kind: TargetGroupBinding
metadata:
  name: platform-api
  namespace: platform-api
spec:
  serviceRef:
    name: platform-api
    port: 8000
  targetGroupARN: <target_group_arn from terraform output>
  targetType: ip
```

## Optional Red Hat SSO entry point

The optional `/sso` and `/sso/{proxy+}` routes use a Python Lambda REQUEST
authorizer. They are disabled by default except in ephemeral config, where
they are enabled for testing. Provision the allowlist parameter in each target
account before sending SSO requests:

```bash
make sso-authorizer-test
make sso-authorizer-package
```

The build targets Python 3.12 on Linux x86_64 and packages pinned PyJWT and
cryptography dependencies. The RC pipeline renders
`regional_cluster.enable_sso_api` into its Terraform inputs and exports it as
`TF_VAR_enable_sso_api`. During the same CodeBuild Terraform apply, Terraform
builds the package on-demand (the CodeBuild image includes Python 3 and pip),
archives it, and uploads it as the Lambda function code. The explicit Make
target can prebuild the ignored local package for development. Set
`regional_cluster.enable_sso_api: true` in environment config only after the
allowlist parameter exists. The Lambda reads a non-secret SSM `String`
parameter containing a non-empty JSON array of Red Hat organization ID
strings (default `/infra/allowed_org_ids`). The Lambda role can read only that
parameter. The allowlist owner and change approval/audit process must be
established by the deploying environment before enabling the route.
Ephemeral config opts in by default for testing, but each ephemeral target
account still needs its allowlist parameter provisioned out-of-band before SSO
requests will be authorized.

Select the SSO realm with `regional_cluster.sso_environment`, which accepts
`production` (default) or `stage`. The Lambda derives both the exact issuer and
JWKS URL from this allowlisted setting; arbitrary hosts cannot be configured.
To switch one environment, set this in its `config/<environment>/defaults.yaml`:

```yaml
regional_cluster:
  sso_environment: stage
```

`production` uses `sso.redhat.com`; `stage` uses `sso.stage.redhat.com`.

The authorizer obtains its trusted signing-key set from the `jwks_uri` in the
Red Hat SSO discovery document. It selects only RSA `RS256` signing keys by
`kid`; non-signing and other-algorithm keys in the JWKS are ignored. Key sets
are cached per Lambda environment with a bounded TTL, and refresh attempts for
unknown key IDs are rate-limited.

The SSO integration strips the `/sso` prefix, derives account ID from the
caller-selected `X-Amz-Caller-Arn`, overwrites backend ARN/account headers with
authorizer context, maps source IP from API Gateway, and clears the `Cookie`
header before forwarding so the `cs_jwt` token never reaches Platform API.
Authorizer-result caching is disabled; signing-key and allowlist caches are
independent and bounded.
Denial logs include only a reason category and API Gateway request ID. Allow
logs include the approved org ID, selected ARN, and request ID. Neither logs
the cookie, token, or other claims.

The selected ARN is a caller-provided selector, not a verified AWS identity or
an ARN bound to the Red Hat SSO user/org. Existing backend enrollment and Cedar
authorization still apply, but a caller can select another supported ARN in
an enrolled account and inherit its grants. The future identity-to-ARN mapping
remains necessary to remove this first-pass risk.

The production Red Hat discovery document at
`https://sso.redhat.com/auth/realms/redhat-external/.well-known/openid-configuration`
advertises the production JWKS endpoint; one fetch confirmed its `keys`/`kid`
format. The provided stage discovery URL returned HTTP 403 from this
environment; no retry was made. The stage issuer/JWKS URLs follow the supplied
realm host, but validate them with stage tokens before relying on that realm.
No endpoint polling is performed.

## Testing

Use `awscurl` to send SigV4-signed requests:

```bash
# Get the invoke URL
terraform output -raw invoke_url

# Test the API
awscurl --service execute-api --region us-west-2 \
  https://abc123.execute-api.us-west-2.amazonaws.com/prod/api/v0/live
```
