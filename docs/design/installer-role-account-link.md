# Customer AWS access for Seaplane

**Date:** 2026-12-01

**Status:** Combined installer role creation and SSO integration PoC flow, with follow-up designs retained below

## Overview

Every customer AWS account needs an installer role. An administrator prepares that role once, and Seaplane uses it for account-level AWS operations, starting with VPC discovery.

Account setup establishes an association between an AWS account, its installer role, and a Red Hat organization. There is one association per AWS account per Seaplane environment, shared across regions. Each ephemeral deployment is a separate environment.

The flow below combines the two PoCs around `rosa create account-roles`, from authentication through role validation and an AWS-authenticated VPC-list request. Integration notes identify where the PoCs need to be joined. Alternatives not used are retained alongside the relevant decisions. Browser user account linking, background operations, and other work outside this flow are preserved in the follow-up section at the end.

```mermaid
flowchart LR
    Identity["Load AWS credentials and RH token"] --> Association["Register Pending association"]
    Association --> Config["Retrieve installer-role configuration"]
    Config --> Role["Create or update installer role"]
    Role --> Ready["Validate role and mark Ready"]
    Ready --> Discovery["List VPCs using installer role"]
```

### Overview

- **Start `rosa create account-roles`.**
  - Load the user's AWS credentials and resolve the caller's AWS account and ARN.
  - Obtain the RH access token through ROSA's login/session integration. The SDK includes it in setup requests alongside AWS SigV4 authentication.
  - Validate the custom prefix and IAM path, leaving room for the `-HCP-ROSA-Installer-Role` suffix.
- **Register the account association: `POST /api/v0/aws-account-access`.**
  - Middleware checks the AWS caller/account match, validates the RH token, and extracts the RH user and organization identities.
  - The API derives the installer-role ARN and creates a Pending association in DynamoDB linking the AWS account, installer role, and RH organization. There is one association per AWS account per environment, shared across regions.
  - An existing association returns `409 Conflict`; setup reads and verifies the registered selection before reusing it.
- **Retrieve the setup configuration: `GET /api/v0/installer-role-config`.**
  - The API authenticates the request, reads the association, and validates its account/environment binding.
  - It returns the role details, jump-role ARN, trust policy, ExternalId, managed-policy ARN, required tags, and assignment/configuration versions.
  - ROSA validates the returned configuration against the selected AWS account and role.
- **Create or update the installer role using the customer's AWS credentials.**
  - Check whether the role exists. Create it if missing, or merge the required jump-role trust into the compatible existing role's trust policy.
  - Attach the installer managed policy and apply the `red-hat-managed` and `seaplane-access` tags.
- **Complete setup: `PUT /api/v0/aws-account-access`.**
  - ROSA sends the assignment ID, resource version, and configuration revision used for role creation.
  - EKS Pod Identity supplies temporary credentials for Platform API's workload role, which has permission to assume the jump role.
  - The API assumes the jump role and then the installer role, and validates the role's identity, trust, ExternalId requirement, policy attachment, and tags.
  - Successful validation marks the association Ready; incomplete setup remains Pending.

## 1. Start account-role setup and establish caller identities

An administrator runs:

```sh
rosa create account-roles
```

ROSA loads the selected AWS credentials and resolves the caller, including through `sts:GetCallerIdentity`. Its configured API address selects the Seaplane environment. The administrator needs permission to invoke setup and create or update the installer role and its policy attachments.

ROSA also obtains the user's Red Hat SSO access token through its login/session integration. The SDK sends it in `X-RH-SSO-Authorization: Bearer <access-token>` before SigV4 signing; the normal `Authorization` header carries the AWS signature. The documented login path uses `rosa login --use-auth-code`, with the OCM connection supplying and refreshing the access token.

**Integration note:** The SSO integration PoC supplies the SDK token-source hook and header transport. The account-role command must initialize the OCM connection and provide that token source when calling the installer-role setup endpoints.

The combined flow identifies the AWS caller and RH user/organization. The authorization policy for who may register an account is follow-up work; the SSO middleware has an org-admin option, currently disabled on its association route.

ROSA validates the custom prefix and IAM path. The prefix must leave room for the `-HCP-ROSA-Installer-Role` suffix within the IAM role-name limit.

**Note:** Is the suffix necessary in v2, or should the custom string be the full role name?

## 2. Register the account association

ROSA calls `POST /api/v0/aws-account-access` with the selected prefix and path. API Gateway authenticates SigV4 and forwards the verified AWS account ID and caller ARN. Platform API middleware checks that the caller ARN belongs to that account. The API derives the installer-role ARN from that trusted account and the selected name/path; the client does not supply a different target account.

The same request carries the RH access token. Middleware validates its JWT signature, issuer, expiration, and required claims, then extracts the RH user ID, organization ID, and org-admin claim into the request context. The organization comes from the verified token, not the request body.

**Integration note:** Attach the SSO integration PoC's middleware to the setup routes and adapt its organization-binding logic into this POST and the account-access record. The unified flow uses this endpoint for registration. Additional administrator/delegation policy is described under follow-up work.

The handler creates a `Pending` association in DynamoDB containing the AWS account ID, environment ID, installer-role ARN, and verified RH organization ID, together with assignment/version identifiers and validation state. JWTs and AWS credentials are not stored. The verified RH user identity is available in the request context; the organization ID is the persistent organization binding. This account-to-organization association is separate from the browser user's saved AWS identity connections described under follow-up work.

All regional APIs in an environment use the same configured table and environment ID, giving one association per account across regions. Each ephemeral environment has its own identity. Creation is atomic, and version checks protect later updates.

An existing association returns `409 Conflict`. Re-running setup reads and verifies the registered selection, then reuses the same role; it does not implicitly replace the role or organization binding.

**Integration note:** The installer role creation PoC returns the existing assignment for an identical POST and conflicts on a changed selection. That idempotent-POST behavior is an **alternative not used in this flow**; align it with the existing-association conflict behavior above. Existing records without an RH organization need verified linking before they are treated as organization-approved.

**Notes:** Prefix and path are currently stored separately but can be derived from the ARN. Role validation could occur during POST; this flow keeps it in the completion PUT after the CLI provisions the role.

**Alternative not used: regional association storage.** The SSO integration PoC stores a typed association in the regional Seaplane database. Independent regional records do not provide the single account/environment assignment used here. Keep its verified organization binding in the shared DynamoDB record instead.

**Alternative not used: per-cluster association.** The v1 pattern stores role information on each cluster, with NodePools resolving it through their parent. That repeats configuration, complicates rotation, and still requires an account-level lookup for discovery before the first cluster exists.

**Alternative not used: a fixed role name/path.** Constructing the ARN from an account ID and fixed name would avoid storing the role ARN, but would remove custom-prefix support.

## 3. Retrieve the installer-role configuration

ROSA calls the read-only `GET /api/v0/installer-role-config`. The same setup authentication and authorization apply. The API reads the caller's association, validates its account/environment binding, and combines it with approved deployment configuration.

The response includes the assignment and version, account/environment, role name/path and ARN, jump-role ARN, installer managed-policy ARN, trust policy, required tags, ExternalId, and configuration revision. ROSA validates the response against the selected account and role before making AWS changes. This GET supplies the association details and role-creation configuration together.

### Publishing the approved configuration

The Platform API Helm chart owns the ConfigMap, read-only file mount, and deployment checksum that triggers a rollout on changes. GitOps supplies the environment ID, jump-role ARN, and DynamoDB table ARN/region, together with the approved installer policy and trust-template version. Platform API loads and validates the file at startup and assembles the GET response from that snapshot and the account association.

**Alternative not used: a database-backed configuration catalog.** Following v1's startup-loader pattern, the application could publish deployment metadata into PostgreSQL and have GET read that catalog. The selected approach serves the loaded configuration directly. Account associations remain separate in DynamoDB.

The configuration endpoint provides the approved installer-role-to-managed-policy mapping.

### Jump-role trust and ExternalId

There is one jump role per environment, shared by regional Seaplane services. The installer role trusts that explicit ARN. Red Hat can change regional workload identities without requiring customers to edit their installer-role trust.

The API sets `sts:ExternalId` to the verified owning AWS account ID. It returns that value to ROSA and uses the same value for role assumption. It is stable across retries, regions, and environments sharing that customer role, and is independent of the RH organization binding. The role's account must still match the authorized AWS account; ExternalId does not replace that ownership check.

**Alternative not used: a generated ExternalId per account/environment.** The earlier design assigned an opaque unique value once and shared it across regional services. The selected design derives the value from the verified AWS account ID and needs no separately assigned ExternalId.

**Alternative not used: the RH organization's external ID as ExternalId.** This follows v1's OCM-role pattern but couples AWS trust to the organization mapping. The selected design uses the AWS account ID.

**Alternative not used: a jump role per region/environment.** Customers could trust all supported regional jump roles or a selected subset. That provides regional separation but adds trusted ARNs and requires trust updates when enabling regions. The shared environment jump role avoids those updates; its location in a regional AWS account does not make the association regional.

## 4. Create or update the customer installer role

Using the customer's AWS credentials, ROSA checks whether the intended installer role exists. It creates the role if missing, or updates the intended compatible managed role. For an existing role, it reads the trust policy and merges the current environment's required jump-role trust while preserving compatible trust for other environments. Several environment associations can refer to the same customer role.

The role trusts the approved jump-role principal and requires the exact ExternalId returned by the API. ROSA attaches the existing installer managed policy, which grants the role permission to perform the required AWS operations in the customer account, and applies the required `red-hat-managed=true` and `seaplane-access=true` tags. The tags are shared role markers, not exclusive ownership by one environment.

**Notes:** Automatic mode should align with v1 without an extra plan-confirmation prompt. If the CLI checks role existence twice, review whether both `GetRole` calls are needed. Review the purpose of both required tags, including why `seaplane-access` is needed.

## 5. Validate the role and complete setup

ROSA calls `PUT /api/v0/aws-account-access` with the assignment ID, resource version, and configuration revision used during creation. The API rejects stale assignment/configuration versions. Completion preserves the organization binding established by POST.

EKS Pod Identity associates Platform API's Kubernetes service account with its IAM workload role, making temporary workload-role credentials available to the AWS SDK. Platform API uses those credentials to assume the environment jump role, then the customer installer role with the expected ExternalId. It checks the actual role ARN/path, required tags, attached installer managed policy, and trust policy. It also verifies that assumption without the ExternalId or with an incorrect value is denied.

Successful validation atomically marks the association `Ready` and records the validated configuration revision. Failed initial validation leaves it `Pending`; failed revalidation returns a previously Ready association to Pending. Partially configured accounts are reported as needing setup. Ready records AWS validation success; POST records the organization derived from the verified RH token.

**Integration note:** Reuse SSO identity validation on completion and check that the RH organization matches the one stored by POST. The installer role creation PoC already provides the AWS validation and state transition.

**Note:** Could preflights perform this validation, as in v1, instead of a separate PUT? This flow retains the explicit completion endpoint, which validates access before discovery or a first cluster.

## 6. Exercise the role through VPC discovery

An AWS-authenticated client calls the selected region's `GET /api/v0/cloud_discovery/vpcs`. The API resolves the caller account's Ready association and requires its validated configuration revision to match the current approved configuration. Using its workload credentials supplied by EKS Pod Identity, it assumes the jump role and installer role, creates an AWS SDK client with the installer-role credentials, and queries AWS in the API's region. Discovery works before any cluster exists.

The request supplies neither an installer-role ARN nor an ExternalId. The API resolves both from the authenticated account and its association. The RH token is used during setup; this VPC request uses the existing AWS-authenticated gateway.

## Follow-up work

The following designs remain part of the intended customer-access model, but extend beyond the combined PoC flow above.

### Open issue: configuration revisions for shared associations

The current installer-role/preflight PoC differs from the combined flow above: it provisions a jump role per regional deployment, but stores one installer-role association per AWS account and environment in a shared DynamoDB table. The configuration endpoint (`GET /api/v0/seaplane_config/installer-role-config`) returns a `configurationRevision`, a SHA-256 hash of the deployment configuration that includes the jump-role ARN. Registration checks the supplied revision against the receiving API's config and stores it on the shared association. Re-registering the same prefix and path replaces the stored revision if it changed.

Two deployments with different jump roles therefore expect different revisions for the same association. After registration in region B, region A's next preflight run can reject the association before attempting STS, even if the customer role trusts both jump roles. Registering again in region A reverses the problem. The revision identifies the configuration submitted at registration; it does not prove which IAM settings were applied. The current VPC discovery path does not compare revisions; it attempts to assume the registered role through the local jump role.

**Options for discussion (no decision yet):**

- **Request-only revision:** Keep the GET-to-POST precondition, but do not persist the hash or compare it during preflight. Keep the operator's local configuration fingerprint so a jump-role change triggers a fresh STS check. STS proves assumability, not that every required tag or managed policy is in place.
- **Per-deployment revisions:** Keep one shared role association but store a revision per stable deployment ID. This preserves registration provenance without one deployment overwriting another's revision.
- **Environment-wide jump role:** Align the deployment with the shared jump-role design above. A single stored revision works only if the other hashed config inputs also match across deployments.

Until this is resolved, do not rely on a shared association for blocking preflight across deployments with different configuration revisions.

### Account linking: connect a browser user to an AWS identity

Neither PoC implements this user-linking flow. The account's organization association and installer role do not establish which AWS identity an individual browser user may act as. A separate **identity connection** links a Red Hat user and an AWS caller identity.

A user signs into Red Hat and runs:

```sh
rosa link account
```

The command uses the user's selected AWS credentials and Red Hat login. It wraps an API operation that verifies both identities and records their connection. It creates no new AWS role and grants no additional Seaplane permissions. One user can connect several AWS identities, and several users can independently connect the same permitted AWS role. This user connection is separate from the account-to-organization association created during account-role setup.

This is a one-time step for each connection, rather than a requirement on every browser login. The stored connection contains identity information, not the user's token or AWS credentials.

**Alternative not used: v1-style browser onboarding.** An administrator creates and links an OCM role to the RH organization, and each browser user creates and links a user role to their RH login. The UI uses those associations to identify available accounts and applies RH permissions. The selected flow uses the account association and saved user identity connections; installer-role setup is common to both approaches.

### Sign into the browser and request discovery

Browser access requires a read-only API that accepts the user’s Red Hat token, identifies the signed-in user, and retrieves their saved AWS identity connections. It returns the AWS account ID and role or user ARN for each connection, giving the UI the information needed to populate an account/identity selector. This lookup uses the saved connections rather than querying AWS for accounts. The user selects an identity, and the UI includes it with subsequent requests.

Browser calls pass through a separate API Gateway with a Lambda authorizer. It validates the Red Hat token issued by the existing sign-in flow. The initial connection-list request requires only that token; subsequent account requests also require the authorizer to confirm that the selected AWS identity is linked to the user.

The UI calls the regional discovery API with the RH token and selected saved identity. The gateway forwards verified identity information to Platform API, which checks discovery permission and follows the same account lookup and role-assumption path described above. The saved identity authorizes the request; the installer role performs the AWS reads.

### Cluster and background operations

Extend the account-level lookup to authorized cluster lifecycle work, including preflight checks and unmanaged OIDC key retrieval. These operations use the owning account stored on the cluster or OIDC configuration to resolve the association. NodePools use their parent cluster's owning account. Discovery and background work share the same role-assumption path.

Customer payloads for cluster creation and OIDC configuration omit the installer-role ARN and ExternalId, as discovery already does. This applies across CLI, Terraform, browser, and direct API clients. Custom role prefixes remain an administrator choice during setup; individual cluster creators do not create their own installer roles or copy role identifiers into requests.

**Alternative not used: optional installer-role overrides.** Clients could expose v1-style `--role-arn` and `--external-id` flags or Terraform attributes and validate supplied values against the approved association. The selected flow resolves them automatically; explicit overrides would require a compatibility justification and must preserve the approved binding.

### Registration and discovery authorization

The intended registration policy requires Red Hat organization-admin authority or a defined ROSAAdmin role, together with AWS authority to authorize the association. ROSAAdmin does not exist today, so it must be implemented before replacing organization-admin authority. Valid credentials establish identities; the policy must explicitly define the AWS permission that authorizes registration. Supporting several organizations for one role also requires explicit ownership and trust rules.

The PoCs do not establish the full administrator/delegation policy or add discovery-specific Cedar grants. Define and enforce those permissions separately from authenticating both identities and validating installer-role access. Ordinary CLI and Terraform operations after setup do not require a Red Hat login.

### Additional role-policy catalog

A broader catalog for other Seaplane roles must use the same approved setup definitions as the installer-role configuration. Delivery through a metadata API, a shared SDK catalog, or both remains open for those roles.

### Maintain and remove access

Extend setup retries into the full maintenance flow: re-running `rosa create account-roles` reuses the existing association and updates the approved compatible role, trust configuration, and policy attachments as needed, then repeats validation. A changed trust template updates the approved configuration and the existing customer role. Trust must require the approved jump-role principal and exact AWS-account ExternalId. Configuration changes require revalidation against the current revision before discovery resumes.

Preserve v1's deletion safeguard: `rosa delete account-roles` refuses to delete a role referenced by an existing cluster. Apply the same principle to the account association: block deletion while clusters or OIDC configurations depend on it. A role shared across environments must also retain the trust needed by its remaining associations.

User-access revocation and service-access revocation remain separate, as in v1. Removing a browser user's saved connection or permissions revokes that user's access after any authorization cache expires; existing clusters continue to use the account's installer role. Customers can also edit the installer role directly in AWS. As in v1, a trust change that prevents role assumption causes subsequent backend access attempts to fail and must be reported as an AWS access error.
