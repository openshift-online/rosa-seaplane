# AWS IAM Authentication for Hosted Clusters

**Last Updated Date**: 2026-12-14

> **Status: In Progress**. The design is agreed and implementation is under way.
> Work is tracked under [ROSAENG-75308](https://redhat.atlassian.net/browse/ROSAENG-75308),
> with operability under [ROSAENG-77796](https://redhat.atlassian.net/browse/ROSAENG-77796).

## Summary

Hosted clusters authenticate users with their AWS IAM identities through a Seaplane-hosted OIDC issuer. The Platform API exchanges a SigV4-authenticated request for a short-lived JWT, gated by a Cedar authorization decision, and the hosted kube-apiserver validates that JWT against a JWKS published on a regional CloudFront distribution. Who may log in is a Cedar decision we own and can tighten per cluster; what they may do is in-cluster RBAC. No customer-side AWS configuration is required.

## Context

- **Problem Statement**: Hosted clusters have no user-facing authentication. The only access today is the `system:admin` client certificate extracted from the management cluster. Customers already authenticate to the Platform API with AWS IAM and expect the same identity to reach the cluster, with an EKS-style CLI experience.

- **Constraints**:
  - AWS IAM is the identity source. The cluster creator must be admin on day 1.
  - The kube-apiserver token webhook (`--authentication-token-webhook-config-file`) is a single slot that OpenShift owns for integrated OAuth and its future authentication plans. We must not take it. This is confirmed with the OAuth team and rules out any webhook-based design.
  - Only the external OIDC path (`Authentication.type: OIDC`) is available, and `oidcProviders` is `MaxItems=1` today. The authentication configuration is service-set; customers do not supply or override it.
  - CLI access must work through a standard `kubectl` exec credential plugin with short-lived credentials.
  - Management clusters have no network path to the Regional Cluster.
  - Who can authenticate must be decided by a control we own.

- **Assumptions**:
  - Cedar policy and attachment storage (`seaplane-api/pkg/authz`) can be written programmatically during cluster creation.
  - Token issuance volume is low: one token per user per cluster per token lifetime (~15 minutes), not per API request.

## Alternatives Considered

1. **`aws-iam-authenticator` KAS sidecar** (the original proof of concept): a sidecar validates presigned `sts:GetCallerIdentity` tokens through the kube-apiserver's token webhook, mirroring EKS exactly. Rejected because it takes the single token-webhook slot that OpenShift owns, which the OAuth team advised explicitly against. It also required a forked HyperShift build, mapped the creator to `system:masters` (bypassing authorization entirely), and had no console story.
2. **OpenShift integrated OAuth server with an OpenID identity provider**: register an issuer as a conventional IDP under the OAuth server, the way GitHub or Google are configured today. Rejected for two reasons:
   - **The OAuth server is not where OpenShift authentication is going.** External OIDC is being reworked by the OAuth team into a standalone webhook token authenticator that will occupy the kube-apiserver's single webhook slot, and that is the track to align to. Confirmed with the OAuth team: external OIDC and a separate webhook cannot run together now or in future, and HyperShift cannot opt out. Building on the integrated OAuth server means building on the form being replaced.
   - **Different token handling, incompatible with the CLI experience we want.** The OAuth server issues opaque, long-lived tokens (24 hours by default) validated through OpenShift's token webhook, not JWTs verified against a JWKS. There is no exec-plugin path, since CLI tokens come from a browser login, so the EKS-style `kubectl` experience is not reachable this way.
3. **AWS-native OIDC via STS outbound identity federation**: the cluster trusts tokens that AWS signs for the customer's own account (`sts:GetWebIdentityToken`), so AWS is the issuer and holds the keys. Built and validated end to end as a POC ([api#534](https://github.com/openshift-online/rosa-seaplane-api/pull/534), [cli#147](https://github.com/openshift-online/rosa-seaplane-cli/pull/147), [seaplane#833](https://github.com/openshift-online/rosa-seaplane/pull/833)). Rejected for two reasons:
   - **No path to the web console.** Console login needs an issuer that serves browser login endpoints, and AWS's account issuer has none. The console would remain unreachable by AWS IAM identity indefinitely, not just in phase 1.
   - **Every customer must opt into a new AWS service.** Outbound identity federation has to be enabled per account (`aws iam enable-outbound-web-identity-federation`) and `sts:GetWebIdentityToken` granted to each principal that logs in. That is an onboarding step in the customer's own account, gating adoption on a change we cannot make for them.

   Also, because AWS issues the tokens, any principal in the account holding the permission can authenticate (as `system:authenticated`, with no access until RBAC grants it), and we have no control that prevents it.

4. **Seaplane-hosted OIDC issuer gated by Cedar** (chosen): Seaplane evaluates Cedar and issues the token itself.

## Design Rationale

Only alternatives 3 and 4 avoid the token webhook, and the difference between them is who issues the token. Owning the issuer keeps a console path open, removes the customer-side AWS setup, and makes who may authenticate a control we own. In exchange we hold signing keys and sit in the login path (see [Risks](#risks)).

For JWT validation through structured authentication configuration, the kube-apiserver fetches only `/.well-known/openid-configuration` and the `jwks_uri` it names. It never calls an authorization or token endpoint. The OIDC surface we publish is therefore two static JSON documents, and `terraform/modules/regional-oidc` already serves exactly this shape for the service-account issuer: private S3 behind CloudFront with Origin Access Control, and zero CloudFront cache TTL so publishing updated issuer documents needs no CDN invalidation. The token exchange is an ordinary SigV4 route alongside the existing cluster routes in `seaplane-api/pkg/server/server.go`, and the authorization decision reuses `seaplane-api/pkg/authz`.

### Issuer Placement

**Chosen: central signing in the Platform API, with the issuer documents served as static files from a regional CloudFront distribution.**

The alternative, a per-cluster token service next to each hosted control plane, would need an access list synced from the Platform API into each cluster, so revocation and any restriction on who may authenticate would only be as fresh as the last sync. It also adds a pod and a public endpoint per cluster, and multiplies key rotation by the cluster count. Its advantage is blast radius: a failure would block login to one cluster rather than the whole region.

Central signing keeps a single evaluation path at the cost of putting the Platform API in the login path, which is **R1** below.

### Signing Key Scope

**Chosen: one asymmetric KMS key and one issuer per region, with the audience scoped to the cluster.**

Every cluster in a region trusts the same issuer and JWKS, and each token names its cluster in `aud`.

Keys are AWS KMS asymmetric (`ECC_NIST_P256`, ES256), **generated in KMS and never imported**, so there is no export path and no key material in memory, on disk or in backups.

### Cedar Model

A single action decides whether a principal may obtain a token for a cluster:

```cedar
action ClusterAuthenticate in [AllActions] appliesTo { principal: [Principal, Role], resource: Cluster, context: RequestContext };
```

The Platform API decides who you are; the cluster's RBAC decides what you can do. The token names the caller's IAM ARN and the cluster it is for, and carries no privilege. Everything a principal can then do inside the cluster is ordinary Kubernetes RBAC against the username `aws:<ARN>`.

The action sits in `AllActions` alongside every other action in the schema. Authenticating is not itself access: without an RBAC binding a principal reaches the API as `system:authenticated` and can do nothing.

### Creator Admin and Extending Access

Nothing is granted automatically. The only privilege anywhere is a claim mapping in the HostedCluster that maps the cluster's recorded creator to `system:cluster-admins`. The creator is a permanent, one-time property of the cluster, so it belongs in the cluster's own configuration.

Who may authenticate is left to the customer. No `ClusterAuthenticate` grant is seeded, so a principal reaches the cluster only once a Cedar policy says so, at whatever granularity the customer wants.

| Goal                                | Cedar grant                             | In-cluster step                                                               |
| ----------------------------------- | --------------------------------------- | ----------------------------------------------------------------------------- |
| Let a role reach the cluster at all | `ClusterAuthenticate` for that role ARN | None, but they can do nothing until bound                                     |
| Give that role read access          | As above                                | `oc create clusterrolebinding dev-view --clusterrole=view --user='aws:<ARN>'` |
| Scope someone to one namespace      | As above                                | A namespaced `RoleBinding` for `aws:<ARN>`                                    |
| A second cluster admin              | As above                                | Bind `aws:<ARN>` to `cluster-admin`                                           |
| The creator                         | Still needed, as for anyone else        | None. Admin comes from the creator claim mapping.                             |

The creator needs a `ClusterAuthenticate` grant like everyone else.

Grants are administered through the existing policy and attachment endpoints (`/api/v0/authz/policies`, `/api/v0/authz/attachments`); this design adds no new access-management API. Attachments made against an IAM **role** ARN already match that role's assumed-role sessions, with the role as a Cedar parent (see [principal matching](https://github.com/openshift-online/rosa-seaplane-api/blob/main/docs/authz/README.md)), so a customer grants to a role once rather than enumerating sessions.

Cross-account login is not a supported use case. A user in another AWS account assumes a role in the owning account, as they would for any other access to it.

Access is governed in two independent places, and revocation differs between them. Removing an RBAC binding takes effect immediately. Removing a Cedar grant stops new tokens at once but leaves an issued one valid for the remainder of its lifetime, at most 15 minutes.

The creator is the exception and has no RBAC binding to remove: their admin comes from the claim mapping, so an already-issued creator token stays admin until it expires, and a lasting change means changing the cluster's recorded creator. An urgent lockout of the creator is therefore bounded by the token lifetime, not immediate.

## Architecture

### Login

```mermaid
sequenceDiagram
    participant User as kubectl
    participant CLI as rosa create token<br/>(exec plugin)
    participant GW as API Gateway
    participant API as Platform API
    participant Cedar as Cedar authorizer
    participant KMS as AWS KMS
    participant KAS as Hosted kube-apiserver
    participant CF as Login OIDC<br/>CloudFront

    User->>CLI: exec credential request
    CLI->>GW: SigV4 POST /api/v0/clusters/{id}/token
    GW->>API: X-Amz-Caller-Arn, X-Amz-Account-Id
    API->>Cedar: ClusterAuthenticate on Cluster
    Cedar-->>API: allow
    API->>KMS: Sign(ES256, regional login key)
    KMS-->>API: signature
    API-->>CLI: JWT (≤15 min)
    CLI-->>User: ExecCredential {token, expirationTimestamp}
    User->>KAS: Authorization: Bearer <JWT>
    KAS->>CF: GET /.well-known/openid-configuration<br/>GET /keys.json (first use)
    KAS->>KAS: verify issuer, signature, audience, expiry
    KAS->>KAS: user aws:<ARN>, RBAC
    KAS-->>User: API response
```

A Cedar denial returns 403 and no token, so a principal without access cannot authenticate to the kube-apiserver at all.

### Token

JOSE header, where `kid` is what a verifier uses to select the key from the JWKS during rotation:

```json
{ "alg": "ES256", "kid": "<key id>" }
```

Claims:

```json
{
  "iss": "https://<login-cf-domain>",
  "sub": "arn:aws:iam::111122223333:role/Developers",
  "aud": "rosa:cluster:<cluster-uid>",
  "iat": "<issued at>",
  "exp": "<=15 minutes after iat>"
}
```

`sub` is the IAM role or user ARN, normalised from the `assumed-role` form that API Gateway reports. Everyone who assumes a given role shares one Kubernetes identity; session identity is not carried. The token carries no groups, so `aud` is the only claim with security weight.

**`sub` is always the pathless role ARN.** An assumed-role ARN (`arn:aws:sts::<acct>:assumed-role/<RoleName>/<session>`) does not carry the role's IAM path, so normalisation cannot recover it: a role created at `/eng/` still yields `arn:aws:iam::<acct>:role/<RoleName>`. Role names are unique within an account regardless of path, so this is unambiguous, but bindings must use the pathless form. Binding `aws:arn:aws:iam::<acct>:role/eng/Dev` fails silently, with the user authenticating successfully and holding no permissions; bind `aws:arn:aws:iam::<acct>:role/Dev` instead. The creator expression compares against the same pathless form. IAM users are different: their ARN carries its path, so a user's `sub` is the full user ARN, path included.

### HostedCluster Configuration

```yaml
spec:
  configuration:
    authentication:
      type: OIDC
      oidcProviders:
        - name: aws-iam
          issuer:
            issuerURL: https://<login-cf-domain>
            audiences: ["rosa:cluster:<cluster-uid>"]
          oidcClients: []
          claimMappings:
            username:
              claim: sub
              prefixPolicy: Prefix
              prefix:
                prefixString: "aws:"
            groups:
              # The cluster creator, fixed at creation.
              expression: "claims.sub == 'arn:aws:iam::111122223333:role/PlatformAdmins' ? ['system:cluster-admins'] : []"
```

The creator expression is the only place privilege is assigned outside RBAC, and it is evaluated by the kube-apiserver, not by us. Everyone else authenticates as `aws:<ARN>` with no groups and is governed entirely by in-cluster RBAC.

The operator renders this configuration, taking the issuer URL from its regional configuration, so changing the issuer is a configuration change that reconciles onto every cluster. The Platform API signs tokens for the same issuer URL, and both are configured from the same regional output.

The hosted kube-apiserver accepts ES256 tokens and evaluates the CEL creator expression; both were verified end to end against a hosted cluster.

### Issuer Documents

The discovery document and JWKS are regional infrastructure rather than runtime state: one pair per region, identical for every cluster, changing only when the signing key changes. They are published by Terraform alongside the key and the bucket, so there is no runtime writer and no publishing logic in the Platform API. The Platform API only checks Cedar and calls `kms:Sign`.

KMS does not rotate asymmetric keys, so we rotate them ourselves as an automated action: create a new key, publish a JWKS carrying both public keys, switch signing to the new `kid`, then drop the old one once the maximum token lifetime has passed (see **R2** and Operability).

The issuing route sets a 15-minute token lifetime. Someone with direct `kms:Sign` access can choose a later expiry. Revoking that access stops further signing. To reject tokens already signed with a compromised key, remove the key from the published JWKS and clear the caches of the hosted kube-apiserver replicas that trust the issuer (see Operability).

## Consequences

### Positive

- Authentication is deny-by-default and governed by a per-cluster Cedar policy. The STS design could express no such restriction at all.
- No customer-side AWS configuration. Customers do not enable outbound identity federation or grant any token permission.
- Access is managed entirely in RBAC after creation, and revocation there is immediate. The HostedCluster is never edited to add or remove a person.
- Access control uses the same Cedar model as the rest of the Platform API.
- The token carries identity only, so the Platform API cannot grant in-cluster rights.
- No new long-running service: the OIDC surface is static files served the same way as the service-account issuer, and the token exchange is a route on an existing API. The only new infrastructure is one S3 bucket, CloudFront distribution and KMS key per region.
- A console login path remains open. Discovery can gain `authorization_endpoint` and `token_endpoint` later without changing the issuer URL, so no cluster is reconfigured when it ships.

### Negative

- The Platform API enters the login path, a regional availability dependency for every cluster's login. Tracked as **R1** under [Risks](#risks).
- Seaplane becomes an identity provider holding keys that grant cluster access. Tracked as **R2** under [Risks](#risks).
- Phase 1 is CLI-only: no web console access until OCPSTRAT-2375 lands, and the service-set configuration means customers cannot substitute their own IDP to get it. Tracked as **R3** under [Risks](#risks).
- A regional signing key means tenant separation rests on the per-cluster `aud` claim rather than on distinct keys. See **R4** under [Risks](#risks).
- Everyone assuming a given IAM role shares one Kubernetes identity, so in-cluster audit attributes actions to the role, not the session. This is inherent to using the role ARN as `sub` and is shared with the STS design.

## Risks

These risks are accepted by this design rather than solved by it. Each needs an owner and a decision outside this document.

### R1: The Platform API becomes a hard dependency for cluster login (highest)

This is the main downside compared to the AWS-native alternative, which kept Seaplane out of the login path.

- **Exposure**: a regional Platform API outage blocks every new login to every hosted cluster in that region. The blast radius is regional and fleet-wide, not per cluster.
- **What limits it**: issued tokens keep working for their remaining lifetime, because validation touches only CloudFront and S3. Clients cache the token until shortly before expiry, so an outage shorter than the ~15-minute token lifetime is largely invisible to users already logged in. A user logging in for the first time during the outage is blocked.
- **What does not limit it**: nothing restores new logins while the Platform API is down. The `system:admin` certificate remains as break-glass for Red Hat, not for customers.
- **Required follow-up**: cluster login must become a named objective in the Platform API SLO, with its own availability target and error budget. The login route should be isolated from heavier cluster-management traffic so that load or a failure elsewhere in the API does not take logins down with it. **Owner: Platform API / SRE. This must be agreed before the feature reaches production.**
- **Mitigation available**: the token endpoint can be split out of the Platform API without changing the rest of the design, either as a separate deployment that changes far less often than the Platform API, or as a Lambda behind the same API Gateway route. Either way a Platform API rollout or incident no longer takes logins down, and only the token endpoint holds `kms:Sign`. Longer term, once OCPSTRAT-2375 lands, customers can add their own identity provider alongside AWS IAM, giving them a login path that does not depend on the Platform API (see **R3**).
- **Escape hatch**: if the agreed SLO cannot be met, the AWS-native STS design (alternative 3) remains implementable and keeps us out of the login path, at the cost of the console path, the customer opt-in, and any control over who may authenticate.

### R2: Seaplane takes on custody of keys that grant cluster access

- **Exposure**: we become an identity provider. We own the signing keys that mint cluster credentials, and with them key generation, rotation, revocation, access logging and incident response for key compromise.
- **What limits it**: private keys never leave AWS KMS, so there is no key material in Platform API memory, on disk, or in backups. Every `Sign` call is recorded in CloudTrail, giving an independent record of every token minted.
- **What does not limit it**: KMS does not rotate asymmetric keys itself.
- **Required follow-up**: rotation is automated in the platform, on a regular schedule and on demand. For planned rotation, overlap the old and new keys until the last token issued with the old key expires. For a compromised key, rehearse emergency revocation across every hosted cluster that trusts the regional issuer. Revocation completes when all affected kube-apiserver replicas reject new authentication attempts using the old key.

### R3: OCPSTRAT-2375 is an unscheduled external dependency

- **Exposure**: [OCPSTRAT-2375](https://redhat.atlassian.net/browse/OCPSTRAT-2375) (multiple IDPs with external OIDC) is In Progress with **no fixVersion and no target date**, and is owned by another team. Because `oidcProviders` is `MaxItems=1` and AWS IAM login occupies the slot, a cluster cannot carry the customer's own IDP alongside it until that lands.
- **Consequence for phase 1**: there is no web console access at all until OCPSTRAT-2375 lands. The authentication configuration is service-set, so this is not a trade the customer can opt out of by supplying their own identity provider instead. Cluster access is CLI-only.
- **What limits it**: this design does not depend on OCPSTRAT-2375 to ship phase 1 CLI login, and the console work can proceed behind it, since adding `authorization_endpoint` to our discovery document does not require reconfiguring any cluster.
- **Required follow-up**: track the dependency actively and get a target release from the owning team. The go-to-market position, that phase 1 is CLI-only with no console and that customers cannot substitute their own IDP, needs explicit BU agreement. **Owner: product / BU, not engineering.**

### R4: A regional signing key leaves tenant separation resting on one claim

- **Exposure**: every cluster in a region trusts the same issuer and JWKS, so the only thing preventing a token minted for one tenant's cluster from being accepted by another tenant's cluster is the per-cluster `aud` claim. A mistake in how audiences are rendered or validated is a cross-tenant breach rather than a bug.
- **What limits it**: the audience is derived mechanically from the cluster UID by the operator, never supplied by a caller, and the kube-apiserver enforces it natively. The usual concern with a shared key does not apply: the private key is generated in KMS and cannot be exported, so there is no leaked-key scenario in which an attacker forges tenant tokens offline. Forgery requires live `kms:Sign` access, which is logged to CloudTrail and revocable.
- **What does not limit it**: a bug in how we construct or render audiences is not caught by anything else, because no cryptographic boundary sits behind it.
- **Required follow-up: review the regional key with Security, and scope down if needed.**
  1. Treat audience rendering and validation as security-critical.
  2. Put the regional key scope in front of Security **as a question**, early, with the non-extractability argument. The answer we need is whether a shared, non-exportable key separated by the audience claim is acceptable, or whether tenant-scoped keys are required regardless.
  3. If the answer is that they are required, scope down to one key and issuer per AWS account. The design accommodates this: it changes which key is selected and what the issuer URL looks like, not the structure. See the cost below.

  **Owner: this team, with Security. Tracked as future work under the operability epic ([ROSAENG-77796](https://redhat.atlassian.net/browse/ROSAENG-77796)).**

- **Scoping down later is a configuration change.** The operator renders each cluster's issuer from its configuration, so moving to per-account keys reconciles onto existing clusters. The cost is operational: every affected cluster's kube-apiserver restarts as it picks up the new issuer, and logins to it fail until it has.

## Cross-Cutting Concerns

### Reliability

- **Scalability**: Token issuance is one request per user per cluster per token lifetime, not per API call, so volume is low and bounded. JWKS serving scales on CloudFront independently of the Platform API. One key and one set of issuer documents per region means none of this grows with the fleet.
- **Observability**: Every issuance is an authorization decision that already emits Cedar provenance (policy and attachment IDs) through `authz.DefaultMetrics` and the denial logging in `writeAuthzDenied`. Issuance, denial and KMS signing failures need metrics and alerts. KMS `Sign` calls appear in CloudTrail, giving an independent audit trail of every token minted.
- **Resiliency**: validation depends only on CloudFront and S3, so a Platform API outage blocks new logins without invalidating issued ones. See **R1** for the full exposure and the required follow-up.

### Security

- A token is bound to one cluster by its `aud` claim. With a regional signing key this claim is what separates tenants, so audience validation is security-critical (see **R4**).
- The token carries no groups and no privilege. The only group assignment anywhere is the creator expression in the cluster's own configuration, evaluated by the kube-apiserver, so the Platform API cannot grant in-cluster rights even if compromised.
- Token lifetime is capped at 15 minutes to bound the value of a stolen token; there is no refresh.
- The login issuer is served from its own storage and distribution, separate from the service-account issuer. The Platform API can sign but cannot write there, so compromising it does not allow publishing an attacker-controlled key.

### Performance

- A KMS `Sign` call adds roughly 10–20 ms to token issuance. At one issuance per user per 15 minutes this is immaterial.
- The kube-apiserver caches JWKS, so steady-state validation is local signature verification. The [OpenShift 4.21 OIDC verifier](https://github.com/openshift/kubernetes/blob/release-4.21/vendor/github.com/coreos/go-oidc/jwks.go#L104-L140) can keep using a cached key as long as it verifies the signature. Cache expiry controls when a failed verification can trigger a JWKS fetch. A removed key therefore has no fixed eviction deadline.
- Zero CloudFront TTL means every JWKS fetch reaches S3. The kube-apiserver maintains its own cache. At this request volume the origin fetches are negligible, as with the service-account issuer.

### Cost

- One KMS asymmetric key per region (about $1 per month) plus roughly $0.03 per 10,000 signatures.
- No new compute: the route runs in the existing Platform API. New infrastructure is one S3 bucket and one CloudFront distribution per region, at negligible traffic.
- Per-account keys would cost about $1 per customer per month; per-cluster keys about $1 per cluster per month.

### Operability

- **Planned key rotation**: create a new KMS key, publish both public keys in the regional JWKS, and switch issuance to the new `kid`. Wait at least 15 minutes after the last token was issued with the old key before removing its public key. Planned rotation requires no kube-apiserver restart.
- **Emergency key revocation**: stop signing with the compromised key, revoke access to it, and serve the replacement JWKS without that key. After confirming the updated JWKS is reachable, roll every kube-apiserver replica in every hosted cluster that trusts the regional issuer. The rollout clears the cached JWKS and token authentication results. Confirm that tokens signed with the old key are rejected and tokens signed with the replacement still work.
- **Deployment**: a bucket, distribution, signing key and published issuer documents per region, all in Terraform. The Platform API's only addition is `kms:Sign` on its existing EKS Pod Identity role, with the key ARN and issuer URL as configuration. The operator is configured with the same issuer URL.
- **Debugging a failed login**: check the Platform API denial log for the Cedar provenance, then confirm the discovery document and JWKS are reachable at the issuer URL, then confirm the HostedCluster's `audiences` matches the cluster UID in the token.
- **Fleet impact**: once a region has a login issuer, every cluster gains AWS IAM login on its next reconcile. Configuring the issuer, or changing it, restarts each hosted kube-apiserver once as it reconciles, and during a change a cluster that has not yet reconciled rejects newly issued tokens.

## Related Documentation

- [Regional OIDC Ownership](regional-oidc-ownership.md): the service-account issuer, a separate concern on separate infrastructure; this design copies its module pattern
- [Kubernetes structured authentication configuration](https://kubernetes.io/docs/reference/access-authn-authz/authentication/#using-authentication-configuration)
- [kube-applier Resource Distribution](kube-applier-architecture.md)
- [Platform API authorization](https://github.com/openshift-online/rosa-seaplane-api/blob/main/docs/authz/README.md)
