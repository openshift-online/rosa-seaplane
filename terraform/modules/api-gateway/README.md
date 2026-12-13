# API Gateway Module

Terraform creates the Platform API REST gateway, VPC Link v2, and internal
load balancer. ArgoCD deploys the Platform API and a TargetGroupBinding to
register the pod IPs with the Terraform-managed target group.

## Backend transports

```mermaid
flowchart LR
    Client["SigV4 client"] --> Gateway["API Gateway REST"]
    Gateway --> Link["VPC Link v2"]
    Link -->|"mTLS mode"| NLB["Private TCP NLB"]
    Link -->|"Compatibility mode"| ALB["Private HTTP ALB"]
    NLB -->|"TLS on 8443"| API["Platform API pod"]
    ALB -->|"HTTP on 8000"| API
```

With `enable_mtls`, the NLB forwards TCP traffic to port 8443 and checks
readiness over port 8081. Before activation, the regional account owner
must enforce an explicit IAM deny of `acm:ExportCertificate` for the
gateway client certificate issued by the dedicated AWS Private CA.
See the [gateway mTLS ADR](../../../docs/design/platform-api-gateway-mtls.md)
for the scope, prerequisites, and verification.

## Testing

Use `awscurl` to send SigV4-signed requests:

```bash
# Get the invoke URL
terraform output -raw invoke_url

# Test the API
awscurl --service execute-api --region us-west-2 \
  https://abc123.execute-api.us-west-2.amazonaws.com/prod/api/v0/live
```
