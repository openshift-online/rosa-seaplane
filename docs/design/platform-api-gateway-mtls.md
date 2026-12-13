# Platform API gateway mutual TLS

- **Status** — Proposed
- **Tracking** — [ROSAENG-1235](https://redhat.atlassian.net/browse/ROSAENG-1235), [ROSAENG-60946](https://redhat.atlassian.net/browse/ROSAENG-60946)

The Platform API consumes identity headers produced by the regional REST API
Gateway after AWS IAM authentication. Authenticate the gateway at the API
process before reading those headers. NetworkPolicy confines the API port to
dedicated load balancer subnets. Certificate verification protects the same
boundary independently of network reachability.

## Gateway and certificates

```mermaid
flowchart LR
    Client["SigV4 client"] --> Gateway["API Gateway REST stage"]
    Gateway --> Link["VPC Link v2"]
    Link --> NLB["Private TCP NLB"]
    NLB --> API["Platform API"]
    Gateway -. "mTLS session terminates at the API" .-> API
    CA["Dedicated AWS Private CA"] --> ACM["ACM client certificate"]
    ACM --> Gateway
    CM["cert-manager"] --> API
```

The NLB listens on TCP 443 and forwards to API pods on TCP 8443. Its IP
target group disables client IP preservation, so NetworkPolicy sees the NLB
subnet addresses. Health checks reach the separate HTTP readiness endpoint on
8081 from the same subnets. Both listeners are on private infrastructure.

ACM requests the stage client certificate from a dedicated AWS Private CA.
ACM private certificates support key export, so the regional account must
deny export of this certificate. Terraform exposes the dedicated issuing CA's
public PEM and SHA-256 for the API trust store. The API also verifies the
gateway certificate's configured DNS name. Cert-manager issues and rotates the
server certificate. API Gateway verifies its name and expiration against the
integration URI. The private HTTPS integration skips backend CA trust-chain
validation. The URI uses the REST API's configured domain, with the
generated execute-api hostname as the fallback. VPC Link v2 routes the
integration to the NLB ARN.

The spike verified this routing and handshake in `us-east-1` with an imported
ACM test client certificate. It reached the backend over TLS 1.2 and verified
the expected certificate fingerprint. Reimport propagated to the stage in
approximately three minutes during the observation.

## Rollout and ownership

Before enabling `enable_api_gateway_mtls`, set `api_gateway_client_ca_arn`
to a dedicated RSA CA and have the account owner enforce the key-export deny.
Deploy the accompanying API image and chart with the cutover. The regional Terraform
apply replaces the ALB route with the NLB route, then the cluster bootstrap
refreshes the gateway trust settings and load balancer binding. This can
interrupt traffic between the infrastructure apply and pod readiness.

Validate the transition on an existing ephemeral environment. Confirm both API
Gateway integrations use the new deployment and verify health, IAM
authentication, certificate rotation, and network policy enforcement. A
rollback to the compatibility mode recreates the ALB and restores its HTTP
backend. Enforce the key-export deny and restrict CA issuance before
relying on the stage as the unique identity-header producer.

The regional pipeline role owns the REST API and should be the only
interactive or workload identity that can modify gateway routing or issue from
the dedicated CA. The account owner must enforce this through an SCP or
permissions boundaries, including control over certificate options and role
assumption.

The owner must explicitly deny `acm:ExportCertificate` on the regional
gateway client certificate. Use its ARN from
`platform_api_gateway_client_certificate_arn` to verify the effective deny.
Protect issuance and replacement before a new certificate becomes active.
Where the RC account permits no certificate exports, a deny on that
account and region's ACM certificate resources covers initial issuance and
replacement. Use policy validation and verify that the deny is attached
before cutover. [AWS certificate types](https://docs.aws.amazon.com/acm/latest/userguide/certificate-types.html#compare-certificate-types) · [ACM IAM actions](https://docs.aws.amazon.com/service-authorization/latest/reference/list_acm.html)

The following statement scopes the deny to a known certificate ARN.

```json
{
  "Effect": "Deny",
  "Action": "acm:ExportCertificate",
  "Resource": "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000"
}
```

Before activation, restrict direct ELB target registration to the load
balancer controller and restrict writes to the API namespace's
TargetGroupBindings, certificate resources, Secrets, ConfigMaps, and
Deployments to ArgoCD and audited break-glass principals. These controls
protect the backend identity resolved through the target group.

When CloudTrail and SNS are configured, verify delivery of unexpected gateway
writes and certificate expiry alerts before promotion. Use a sample CloudTrail
record that identifies the gateway client certificate to check the export alert.
Validate the approved cryptographic module in the API build.

## RHOBS

The RHOBS ALB keeps its path routing. With `enable_rhobs_ingress_hardening`,
the gateway speaks HTTPS to the ALB using its configured ACM certificate and
FIPS TLS policy. NetworkPolicy limits ingress to named in-cluster consumers and
the load balancer subnets, and the REST resource policy restricts write routes
to the corresponding management-cluster roles. The ALB terminates HTTPS and
retains its existing backend protocol.
