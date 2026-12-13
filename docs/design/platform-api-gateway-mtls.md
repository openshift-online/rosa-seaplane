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
    CA["Dedicated AWS Private CA"] --> ACM["Nonexportable ACM client certificate"]
    ACM --> Gateway
    CM["cert-manager"] --> API
```

The NLB listens on TCP 443 and forwards to API pods on TCP 8443. Its IP
target group disables client IP preservation, so NetworkPolicy sees the NLB
subnet addresses. Health checks reach the separate HTTP readiness endpoint on
8081 from the same subnets. Both listeners are on private infrastructure.

ACM requests the stage client certificate from a dedicated AWS Private CA with
private key export disabled. Terraform exposes the dedicated issuing CA's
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
to a dedicated CA that can issue nonexportable ACM client certificates. Deploy
the accompanying API image and chart with the cutover. The regional Terraform
apply replaces the ALB route with the NLB route, then the cluster bootstrap
refreshes the gateway trust settings and load balancer binding. This can
interrupt traffic between the infrastructure apply and pod readiness.

Validate the transition on an existing ephemeral environment. Confirm both API
Gateway integrations use the new deployment and verify health, IAM
authentication, certificate rotation, and network policy enforcement. A
rollback to the compatibility mode recreates the ALB and restores its HTTP
backend. Disabling key export and restricting CA issuance are prerequisites for
treating the stage as the unique identity-header producer.

The regional pipeline role owns the REST API and should be the only
interactive or workload identity that can modify gateway routing or issue from
the dedicated CA. The account owner must enforce this through an SCP or
permissions boundaries, including control over certificate options and role
assumption. The regional alerting setup can report unexpected control-plane
writes and nearing ACM certificate expiry through the existing SNS topic.
Before activation, restrict direct ELB target registration to the load
balancer controller and restrict writes to the API namespace's
TargetGroupBindings, certificate resources, Secrets, ConfigMaps, and
Deployments to ArgoCD and audited break-glass principals. These controls
protect the backend identity resolved through the target group.

When CloudTrail and SNS are configured, verify delivery of unexpected gateway
writes and certificate expiry alerts before promotion. Validate the approved
cryptographic module in the API build.

## RHOBS

The RHOBS ALB keeps its path routing. With `enable_rhobs_ingress_hardening`,
the gateway speaks HTTPS to the ALB using its configured ACM certificate and
FIPS TLS policy. NetworkPolicy limits ingress to named in-cluster consumers and
the load balancer subnets, and the REST resource policy restricts write routes
to the corresponding management-cluster roles. The ALB terminates HTTPS and
retains its existing backend protocol.
