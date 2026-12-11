# Red Hat SSO authorizer for Platform API

## Goal and scope

Add an SSO-authenticated proxy path to the existing regional API Gateway while preserving the current SigV4 endpoint. All first-pass source, Terraform, configuration, and tests live in `rosa-seaplane`. No `rosa-seaplane-api` changes are expected: Platform API already consumes the gateway identity headers, enforces account enrollment and Cedar policy, and validates account/ARN consistency.

## Gateway routing

- Keep the existing `ANY /{proxy+}` method on `AWS_IAM` unchanged.
- Add `ANY /sso` and `ANY /sso/{proxy+}` methods using the Python Lambda `REQUEST` authorizer. These routes cover the Platform API surface; strip `/sso` before proxying through the existing VPC Link and ALB.
- Existing unprefixed routes remain SigV4. A different custom hostname is optional but does not select the authorizer by itself; `/sso` is the SSO boundary.
- Disable API Gateway authorizer-result caching. The authorizer output depends on the selected ARN as well as the token.

## Token extraction and validation

- Accept either `Authorization: Bearer <JWT>` or a `cs_jwt` cookie.
- If both credentials are present, use the Bearer token. If an `Authorization` header is present but malformed or uses another scheme, deny rather than falling back to the cookie. Reject duplicate/ambiguous `cs_jwt` cookies.
- Use Python 3.12 and PyJWT. Validate RS256 signatures using the trusted Red Hat SSO JWKS endpoint selected from a fixed production/stage configuration; never accept token-provided key URLs.
- Require the exact configured issuer (`https://sso.redhat.com/auth/realms/redhat-external` in production; stage uses the stage realm), an `aud` array containing `cloud-services`, and a valid `exp`; validate `nbf` when present. Select keys by `kid` and reject unsupported algorithms.
- Extract `org_id` as a top-level string claim. Reject missing, numeric, boolean, null, or malformed values. The committed `crcauthlib` test JWT fixture has a numeric `org_id` despite the production contract being string; treat that as a fixture inconsistency, not a reason to coerce production claims.
- Missing credentials return 401. Invalid/untrusted tokens, unsupported ARN, and non-allowlisted orgs are denied (403). Authorizer dependency/configuration failures fail closed and may surface as 5xx.

## JWKS key rotation and caching

The authorizer fetches the configured Red Hat JWKS/public-key set directly. Cache the key set in module memory per Lambda execution environment for a bounded TTL. Current default/configuration is **3,600 seconds (1 hour)**. An unknown `kid` can trigger an early refresh, rate-limited to once per **30 seconds per execution environment**. On TTL expiry, refresh synchronously before using a key; if refresh fails, fail closed rather than using an expired key set. Cold starts and concurrent Lambda environments have independent caches. JWT `exp` is separate from the JWKS cache TTL.

## Organization allowlist

- Read `/infra/allowed_org_ids` directly from SSM using a Lambda role scoped to `ssm:GetParameter` on that parameter.
- The SSM `String` value is a JSON array of RH Org ID strings, for example `["123456","789012"]`.
- Cache the allowlist for a bounded interval (current default: 60 seconds). Missing, empty, malformed, or unavailable SSM configuration fails closed; never invoke Platform API on an allowlist lookup failure.
- No Kubernetes ConfigMap or Secret is needed.

## AWS ARN and backend identity

- The caller supplies `X-Amz-Caller-Arn` as an untrusted principal selector. Accept only backend-supported commercial AWS IAM user or STS assumed-role session ARNs; reject direct role ARNs and unsupported partitions/types.
- Derive the 12-digit account ID from the ARN. The authorizer returns the selected ARN and derived account ID in authorizer context; API Gateway overwrites backend `X-Amz-Caller-Arn` and `X-Amz-Account-Id` with those values. Map `X-Amz-Source-Ip` from API Gateway context, never a caller forwarding header.
- Preserve Platform API enrollment and Cedar checks. Platform API remains unchanged.
- On both SSO integrations, clear `Cookie` and `Authorization` before forwarding so neither credential reaches Platform API. Never log or return tokens.

### Accepted first-pass risk

The initial scope is to validate Red Hat token verification, Org ID allowlisting, and gateway-to-Platform-API identity forwarding without blocking integration/ephemeral testing on a database schema and mapping-management API. SSO is enabled in integration and ephemeral and remains disabled in stage. The planned replacement is described under [Managed RH Org ID-to-ARN mappings](#managed-rh-org-id-to-arn-mappings).

A valid token from an allowlisted RH organization may select any backend-supported ARN; the token does not prove the user owns or is associated with that ARN. The selected principal may inherit that ARN's grants in an enrolled AWS account. This is an explicitly accepted, non-production first-pass risk—not a claim that Red Hat SSO verifies ownership of the ARN.

## Future work

### Replace the Python Lambda authorizer with Go

The first-pass authorizer is Python. A later phase will reimplement the Lambda authorizer in Go while preserving the established token and gateway contract: `Authorization: Bearer` or `cs_jwt`, RH signature/issuer/audience/claim validation, SSM Org ID allowlisting, JWKS caching/rotation, ARN selection, and fail-closed behavior. Build and test the Go authorizer through Konflux, publish/promote its deployable artifact to ECR, then update the Lambda packaging/deployment in `rosa-seaplane`. Keep this migration separate from the Platform API mapping-management work below.

### Managed RH Org ID-to-ARN mappings

Replace the first-pass caller-selected ARN trust with a database-backed association from verified Red Hat `org_id` values to permitted AWS ARNs. Before forwarding an SSO request, resolve the verified Org ID and require the selected ARN to be mapped to that org. Derive the account ID from the mapped ARN and retain backend account-enrollment/Cedar checks. This prevents selecting arbitrary unmapped ARNs. An org-level mapping still lets any member of that org select any ARN mapped to it; include the stable SSO subject in the key if individual-user-to-ARN binding is required.

#### Mapping management API in Platform API

- Add Go management endpoints to the existing Platform API (likely in `rosa-seaplane-api`) for creating, listing/reading, and deleting or disabling Org ID-to-ARN associations. Exact routes and update semantics remain to be designed; this is not part of the Lambda authorizer API.
- Authenticate and authorize mapping administrators; bind management to the RH organization they administer, prevent arbitrary cross-org writes, validate ARNs against Platform API's supported formats, and audit the actor, organization, ARN, and changes without storing JWTs.
- Define how verified RH identity/org context reaches Platform API for these endpoints and for mapping enforcement. It must be gateway-generated and not caller-forgeable; do not trust a raw client-supplied Org ID header.
- Define the persistence model, uniqueness/ownership constraints, lifecycle and revocation semantics, and how administrators initially enroll mappings. Decide whether to use Platform API's existing database or another database.

#### Restricting SSO authorization by API operation

Decide whether SSO should be limited to selected API paths/methods, whether Cedar should make decisions based on authentication source, or whether both controls are needed:

- **Gateway/API path-method allowlist:** restrict which operations are exposed through `/sso`. This is a coarse boundary and should fail closed for methods not explicitly allowed.
- **Cedar authentication-source context:** pass a gateway-generated, non-caller-controlled source value (for example, `sigv4` or `rh_sso`) into Platform API's request context and let Cedar policies allow/forbid actions based on source, method, and resource. This requires Go Platform API changes and policy/schema/test updates; never trust a caller-supplied source header.
- Consider using the gateway allowlist to define the SSO surface and Cedar source conditions for finer-grained authorization. Document the policy ownership and behavior for every API operation.

Before rollout, test mapping CRUD authorization, org isolation, ARN/account consistency, revocation/cache delay, source/method denials, header spoofing, and migration from first-pass allowlist-only behavior.

## Verification and rollout

- Unit-test cookie and Bearer token paths, Bearer precedence, malformed/unsupported Authorization, duplicate cookies, JWT signature/issuer/audience/expiry/org validation, allowlist denial/failure, JWKS TTL/unknown-`kid` refresh, and ensure credentials do not appear in logs or authorizer context.
- Verify the two SSO integrations strip `/sso`, overwrite identity headers, map gateway source IP, and clear Cookie/Authorization. Verify existing SigV4 calls remain unchanged and backend bypass/header spoofing is prevented.
- Run the authorizer tests, Terraform formatting/validation, rendered configuration checks, and `make pre-push` where the required tooling is available. Exercise allowed/denied requests and key rotation in a non-production environment before rollout.
