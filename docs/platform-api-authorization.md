# Configure Platform API authorization

This repo provisions the authz DynamoDB tables and API IAM, delivers table names,
and seeds the first grants directly into DynamoDB from CI. See the API
repo's [runtime](https://github.com/openshift-online/rosa-seaplane-api/blob/main/docs/authz/README.md),
[management](https://github.com/openshift-online/rosa-seaplane-api/blob/main/docs/authz/management.md),
and [storage](https://github.com/openshift-online/rosa-seaplane-api/blob/main/docs/authz/storage-contract.md)
contracts for permission and API behavior.

## Prepare the deployment

1. Verify gateway-only access. The API trusts `X-Amz-Account-Id` and
   `X-Amz-Caller-Arn`; direct access to port 8000 allows impersonation. ClusterIP
   does not enforce this boundary. Gateway isolation remains unverified.
2. Approve the region, three table names, account IDs, and retention/recovery
   owner.
3. The RC creates the tables. `regional_cluster.authz_dynamodb_deletion_protection`
   (default `true`) enables deletion protection, PITR, and the
   `platform-janitor/lifecycle=ignore` tag, which both janitor configs skip. Other
   cleanup systems need the same exclusion. Integration, stage, and ephemeral set
   it to `false`, so their tables are destroyed with the RC. CI reseeds their
   grants.
4. Set these source values in `config/<environment>/defaults.yaml` or the region
   override. For ephemeral environments, use `.ephemeral-env/defaults.yaml`.
   - `regional_cluster.authz_tables` only if the provisioned tables differ from the
     default `<deployment_name>-authz-{policies,global,regional}`.
   - `applications.regional-cluster.seaplane-api.app.image`, pointing to a built,
     available API image that reads `AUTHZ_*_TABLE`.
   - The platform-api dependency revision in
     `argocd/config/regional-cluster/seaplane-api/Chart.sources.yaml`, pointing to
     an API revision whose chart reads the authz table names.
   - Use a compatible operator image. Configured image pins remain unverified.
5. Render and inspect before deployment:

   ```sh
   uv run scripts/render.py
    helm template seaplane-api argocd/config/regional-cluster/seaplane-api \
     --set global.aws_region=us-east-1 \
     -f deploy/ephemeral/us-east-1/argocd-values-regional-cluster.yaml
   ```

The API chart fails on missing table names. The API validates them at startup.

## Storage and runtime identity

The RC root creates three ordinary regional tables with string `pk`/`sk` keys,
on-demand billing, and encryption (module `terraform/modules/authz-tables`), plus
PITR and deletion protection when enabled. It creates no replicas. Destroying
protected tables requires a separate approved procedure.

The RC root also associates `platform-api/platform-api-sa`
with permissions on their exact same-account, same-region ARNs. Allowed operations
are `GetItem`, `BatchGetItem`, `Query`, `PutItem`, `DeleteItem`, and
`ConditionCheckItem`. There is no scan, table administration, or operator role
expansion. Runtime IAM does not grant management API authority.

The regional-cluster `platform-api` chart aliases its vendored API dependency as
`seaplane-api` and passes it `regional_cluster.authz_tables`
(`seaplane-api/charts` in `rosa-seaplane-api`), which sets
`AUTHZ_{POLICY,GLOBAL,REGIONAL}_TABLE`. Env changes roll the Deployment.
ServiceMonitor scrapes port 9090 at `/metrics`.

## Enroll AWS accounts

Every AWS account that calls the API must be enrolled, including the RC's own
account, which the e2e suites call from. With RC credentials, enroll an account:

```sh
awscurl --service execute-api -X POST -H 'Content-Type: application/json' \
  -d '{"accountId":"<approved-12-digit-account-id>"}' "$API_URL/api/v0/accounts"
```

Unenroll it:

```sh
awscurl --service execute-api -X DELETE \
  "$API_URL/api/v0/accounts/<approved-12-digit-account-id>"
```

Both return 204 idempotently. Enrollment grants no permissions.
Enrolling an account is separate from registering a ManagementCluster. Ephemeral wrappers
also provide `ephemeral-post-account-shell` and `ephemeral-delete-account-shell`.
ManagementClusters register separately through `MANAGEMENT_CLUSTERS`, delivered
as `global.management_clusters`; the RC pipeline waits for the API.

## Seed the first grants

After enrollment, `ci/e2e-tests.sh` uses `rrp-rc` to seed two grants for
`rosa-seaplane-account-admin` in the RC's `<deployment_name>-authz-*` tables
(`ZOA_DEPLOYMENT_NAME` or the region).

- `e2e-all-actions` grants `AllActions` for customer resources except requests that write the `authz-deny-probe` label.
- `e2e-policy-admin` grants `PolicyAdmin` to manage policies and grant or revoke access for others.

To target a different caller, pass either `USER_NAME` for an exact IAM user or
`ROLE_NAME` for all sessions of a role. Use the bare IAM name without a path.
Enroll once per account and environment, then seed the intended caller.

```sh
make ephemeral-post-account-shell ACCOUNT_ID=<12-digit-id> [ID=<env-id>]
make ephemeral-seed-authz-shell ACCOUNT_ID=<12-digit-id> [ID=<env-id>]

make int-post-account-shell ACCOUNT_ID=<12-digit-id>
make int-seed-authz-shell ACCOUNT_ID=<12-digit-id> USER_NAME=<user-name>

make stage-post-account-shell ACCOUNT_ID=<12-digit-id>
make stage-seed-authz-shell ACCOUNT_ID=<12-digit-id> USER_NAME=<user-name>
# Or grant access to a role
make stage-seed-authz-shell ACCOUNT_ID=<12-digit-id> ROLE_NAME=<role-name>
```

**On stage**, specifying `USER_NAME` or `ROLE_NAME` grants only `AllActions`.
Add `SEED_POLICY_ADMIN=true` on the Make command line to include `PolicyAdmin`.
Omitting both names seeds both grants for `rosa-seaplane-account-admin`.
Integration and ephemeral targets seed both grants by default.

To seed directly with `rrp-rc` credentials, run
`scripts/dev/seed-authz-grants.sh <account-id> <deployment_name>`.
Set `SEED_POLICY_ADMIN=false` to skip policy administration. Rerunning the seed
never revokes existing grants.

Each policy and each attachment is a separate conditional write with a fixed ID,
so a rerun skips existing records and recreates deleted ones. Changing a seeded
grant means deleting it through the management API first. Inspect the rows:

```sh
aws dynamodb query --table-name us-east-1-authz-policies \
  --key-condition-expression pk=:pk --expression-attribute-values '{":pk":{"S":"ACCOUNT#<account-id>"}}'
```

A developer account needs `rosa-seaplane-account-admin`, or any identity with
DynamoDB write access to the RC account's tables, to seed its own grants the same
way. A broken grant is repaired the same way: delete or overwrite its rows
directly.

## Verify locally and after deployment

```sh
ci/run-unit-tests.sh
make check-rendered-files helm-lint terraform-validate
```

Local tests do not establish deployment readiness. Verify gateway isolation,
negative IAM cases, allowed requests, denial, revocation, backend failure, metrics,
cross-account MC lifecycle/cleanup, and deletion protection on production tables.
