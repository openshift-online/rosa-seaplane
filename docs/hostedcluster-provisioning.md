# Provision a Hosted Cluster

This guide describes how to provision a ROSA HCP cluster on staging and access its kube-apiserver.

Staging is the path below. [Integration](#integration) uses the same commands with a different API URL and a different ZOA login. Ephemeral environments are covered in [Development Environment](development-environment.md).

## Prerequisites

You need a Red Hat identity, two CLIs, and an AWS account that will own the worker nodes.

### Red Hat access

1. Connect to the Red Hat VPN.
2. Get a Kerberos ticket: `kinit <your-principal>@IPA.REDHAT.COM`.
3. Install [`rh-aws-saml-login`](https://github.com/app-sre/rh-aws-saml-login) (`uv tool install rh-aws-saml-login -p python3.14`).

### Tools

- `git`, `jq`, [GNU make](https://www.gnu.org/software/make/), and the AWS CLI. `make rosa` needs `make`. On macOS, `xcode-select --install` provides it.
- [Go](https://go.dev/doc/install), required for `make rosa` and `make install`.
- [uv](https://docs.astral.sh/uv/getting-started/installation/), required for `uv tool install`.
- [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html), required for `zoa session start`.

### ROSA CLI

Build the `seaplane-v2` branch. A system `rosa` binary talks to a different API.

```bash
git clone https://github.com/openshift/rosa.git
cd rosa
git checkout seaplane-v2
make rosa
```

Run the commands in this guide as `./bin/rosa` from that checkout. `make install` copies the binary to `$(go env GOPATH)/bin`; put that directory on `PATH` only if you want `rosa` to mean this build.

### ZOA CLI

Kube-apiserver access uses the `zoa` CLI from [rosa-seaplane-zoa](https://github.com/openshift-online/rosa-seaplane-zoa). Install a release binary ([CLI reference](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/reference/cli-reference.md#install)) and confirm `zoa version` runs.

Your app-interface user needs the stage ZOA operator role `rosa-seaplane-zoa-operator-stage`. Resolved logins for every environment are in [ZOA operator access](https://github.com/openshift-online/rosa-seaplane-internal/blob/main/docs/onboarding/zoa-operator-access.md). If that role is missing, ask for it in [Where to get help](#where-to-get-help) before the access section. Cluster creation does not require it; reaching the kube-apiserver does.

## Allowlisting

Only a **Red Hat employee** may enroll an account on staging, and only a **Red Hat-controlled AWS account** (the account where worker nodes will run). Enrollment is once per account per environment. Accounts enrolled before the Cedar authorization rollout must be enrolled again.

### Worker-node credentials

`rosa` runs as `rosa-seaplane-account-admin` in the worker-node account. That login is separate from the ZOA operator login in [Reach the kube-apiserver](#reach-the-kube-apiserver).

On staging the worker account is the HCP account `673498377665`. The role trusts the stage control admin role. Account ids are listed in [stage account details](https://github.com/openshift-online/rosa-seaplane-internal/blob/main/docs/stage-account-details.md). To use another allowlisted account, put its id in the role ARN below. If that role does not exist yet, say so in the [request path](#request-path).

```bash
rh-aws-saml-login rosa-hyperfleet-stage-control/875294334413-rosa-hyperfleet-stage-admin

creds=$(aws sts assume-role \
  --role-arn arn:aws:iam::673498377665:role/rosa-seaplane-account-admin \
  --role-session-name rosa-hcp \
  --output json)

export AWS_ACCESS_KEY_ID=$(echo "$creds" | jq -r .Credentials.AccessKeyId)
export AWS_SECRET_ACCESS_KEY=$(echo "$creds" | jq -r .Credentials.SecretAccessKey)
export AWS_SESSION_TOKEN=$(echo "$creds" | jq -r .Credentials.SessionToken)

aws sts get-caller-identity
```

`Account` must be the worker account, and `Arn` must contain `assumed-role/rosa-seaplane-account-admin`. If assume-role is denied, request the stage control admin role `rosa-hyperfleet-stage-admin` in [Where to get help](#where-to-get-help).

Keep this shell for every `rosa` command. The exported keys override later AWS logins. The ZOA section clears them before its own login.

Use the `Account` value from `aws sts get-caller-identity` as `<12-digit-account-id>` below. Enrollment grants no API permissions. The first grants are attached to `arn:aws:iam::<account-id>:role/rosa-seaplane-account-admin` in that account. `rosa` must run as that role.

### Self-service

Use this path when you can open a stage Platform API shell (`make stage-shell` from a checkout of this repo). That shell signs as the regional cluster account. Red Hat employees without that role use the [request path](#request-path).

From `make stage-shell` (`API_URL`, `AWS_REGION`, and `AWS_PROFILE=rrp-rc` are already set):

```bash
awscurl --service execute-api --region "$AWS_REGION" \
  -X POST "$API_URL/api/v0/accounts" \
  -H "Content-Type: application/json" \
  -d '{"accountId": "<12-digit-account-id>"}'
```

A success response enrolls the account. If the account is already enrolled, continue to grants.

The shell does not contain this repo. Clone it there and seed the first grants. The table prefix on staging is the region, `us-east-1`. The profile is already `rrp-rc`.

```bash
git clone --depth 1 https://github.com/openshift-online/rosa-seaplane.git
rosa-seaplane/scripts/dev/seed-authz-grants.sh <12-digit-account-id> us-east-1
```

Details: [Enroll AWS accounts](platform-api-authorization.md#enroll-aws-accounts) and [Seed the first grants](platform-api-authorization.md#seed-the-first-grants).

### Request path

If you cannot run `make stage-shell`, post in `#team-rosa-seaplane` and mention `@rrp-team-ic`. Include:

| Field          | What to send                                                                                                    |
| -------------- | --------------------------------------------------------------------------------------------------------------- |
| Environment    | `stage`                                                                                                         |
| Region         | `us-east-1`                                                                                                     |
| AWS account ID | 12 digits from `aws sts get-caller-identity`                                                                    |
| Caller ARN     | The principal `rosa` will use. Ask for `role/rosa-seaplane-account-admin` unless you need a different principal |
| Role           | Whether `rosa-seaplane-account-admin` already exists in that account                                            |
| Grants         | Ask to enroll the account **and** seed the first grants. Enrollment alone cannot create a cluster               |

Wait until whoever picks up the request confirms both steps. Then `aws sts get-caller-identity` must show that account and that role.

## Create a cluster

Run this section in the worker-node shell from [Worker-node credentials](#worker-node-credentials).

```bash
aws sts get-caller-identity

# Staging Platform API. Integration is listed at the end of this guide.
API_URL=https://api.us-east-1.stg0.rosa.devshift.org
REGION=us-east-1

# 18 characters or fewer. The control-plane namespace is
# cluster-<uuid>-<name> and must fit in 63 characters.
CLUSTER_NAME=<pick-a-name>

./bin/rosa login --seaplane-url "$API_URL"
./bin/rosa whoami
```

`whoami` must show the enrolled account. Then:

```bash
./bin/rosa list clusters

./bin/rosa create oidc-config --managed --mode auto
./bin/rosa list oidc-config
```

Copy the OIDC config ID from that list.

```bash
OIDC_ID=<oidc-config-id>

./bin/rosa create operator-roles --hosted-cp --oidc-config-id "$OIDC_ID" --mode auto --prefix "$CLUSTER_NAME"

./bin/rosa create network \
  --mode auto \
  --param ClusterName="$CLUSTER_NAME" \
  --param Name="$CLUSTER_NAME-vpc" \
  --param Region="$REGION" \
  --param VpcCidr=10.0.0.0/16

SUBNETS=$(aws cloudformation describe-stacks \
  --stack-name "$CLUSTER_NAME-vpc" \
  --query 'Stacks[0].Outputs' \
  --region "$REGION" \
  | jq -r '[ .[] | select(.OutputKey | contains("Subnets")).OutputValue ] | join(",")')

./bin/rosa create cluster \
  --cluster-name="$CLUSTER_NAME" -y \
  --region "$REGION" \
  --operator-roles-prefix "$CLUSTER_NAME" \
  --subnet-ids "$SUBNETS" \
  --hosted-cp \
  --compute-machine-type m5.xlarge \
  --oidc-config-id "$OIDC_ID" \
  --version quay.io/openshift-release-dev/ocp-release:5.0.0-rc.7-multi
```

If create rejects that release image, ask in [Where to get help](#where-to-get-help) for the payload staging accepts right now. Do not point the flag at an unrelated build.

`$SUBNETS` is a comma-separated list. Pass one of those subnet IDs to the machine pool:

```bash
echo "$SUBNETS"

./bin/rosa create machinepool \
  --cluster="$CLUSTER_NAME" \
  --name=workers \
  --replicas=2 \
  --instance-type=m5.xlarge \
  --subnet <one-subnet-id> \
  --region "$REGION"

./bin/rosa list clusters
./bin/rosa list machinepool -c "$CLUSTER_NAME"
```

Wait until the cluster `STATE` is `Ready` before the next section. Creating more than five hosted clusters in one account needs NAT gateway quota above the default of five.

The `ID` column is the cluster UUID. The management-cluster namespace is `cluster-<that-id>`.

```bash
CLUSTER_ID=<id-from-rosa-list-clusters>
```

## Reach the kube-apiserver

There is no laptop kubeconfig download yet. Access is the temporary management-cluster Trusted Action from ROSAENG-76828, `get_hosted_kubeconfig`. It reads the hosted cluster admin kubeconfig (`<name>-admin-kubeconfig`) and returns it unchanged. A custom API DNS secret named `<name>-custom-admin-kubeconfig` is left in place. `get_secret` cannot read `cluster-*` namespaces.

Run it from a ZOA boundary session on the **management cluster**, which is in the network that can reach the control plane. The laptop `kubectl` against that API server is not this path.

Open a shell for the ZOA login. A shell started from the worker-node shell still has those exported keys, so clear them before logging into the **stage central** account with the ZOA operator role:

```bash
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

rh-aws-saml-login rosa-hyperfleet-stage-control/875294334413-rosa-seaplane-zoa-operator-stage

zoa deployments
zoa targets <deployment>
```

Staging's deployment name is the one `zoa deployments` prints (today `us-east-1`). The management-cluster target is `mc01` unless `zoa targets` lists another. Start the session on that target. `--reason` is required (a Jira issue or a PagerDuty incident such as `#123456`).

```bash
zoa session start <deployment> mc01 --reason ROSAENG-1234
```

You land in the boundary shell. Laptop variables such as `CLUSTER_ID` are not set there; paste the id and name from the create section. Confirm the action is in the catalog, then read the kubeconfig. The output is an admin credential: write it to a file in this session, and do not paste it into chat or git.

```bash
zoa describe get_hosted_kubeconfig

zoa run get_hosted_kubeconfig \
  --namespace "cluster-<cluster-id>" \
  --reason ROSAENG-1234 \
  -o json \
  | jq -r '.output.kubeconfig' > "$HOME/<cluster-name>.kubeconfig"

kubectl --kubeconfig "$HOME/<cluster-name>.kubeconfig" get --raw='/readyz'
kubectl --kubeconfig "$HOME/<cluster-name>.kubeconfig" get nodes
```

`readyz` returning `ok` means this shell reached the hosted kube-apiserver.

If `zoa describe get_hosted_kubeconfig` says the action is unknown, the management cluster has not applied the ZOA image that contains it yet. Ask in [Where to get help](#where-to-get-help). If the summary says there is no admin kubeconfig, the control plane secret is not ready; wait until the cluster is `Ready` and run the action again.

Leave the shell with `exit`. That does not end the session. From the laptop:

```bash
zoa session terminate <deployment>/<session-id>
```

The session id is on the first line of the boundary prompt. Further session commands: [ZOA operator workflow](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/guides/operator-workflow.md).

## Cleanup

Clusters are deleted after **24 hours** by a platform cleanup job. To delete one sooner, from the ROSA checkout, still using the worker-node account:

```bash
./bin/rosa delete cluster -c "$CLUSTER_NAME"
```

The CloudFormation stacks in your account (`cluster-iam`, `cluster-vpc`, `cluster-oidc` for this flow, named from the cluster) are not deleted by the cleanup job or by `rosa delete cluster`. Reuse them for the next cluster with the same name, or delete the network stack yourself. Operator roles and the OIDC provider are removed with:

```bash
./bin/rosa delete operator-roles --prefix "$CLUSTER_NAME"
./bin/rosa delete oidc-provider --oidc-config-id "$OIDC_ID"
```

Wait until the cluster is gone before those two commands. Admin force-cleanup is [Hosted Cluster Teardown](hostedcluster-teardown.md), and it is not part of this flow.

## Where to get help

`#team-rosa-seaplane`, mentioning `@rrp-team-ic`.

Include the environment (`stage`), region, AWS account ID, cluster name, cluster ID, the command, and the error text. Do not include kubeconfig contents, tokens, or cloud credentials.

## Integration

Same flow, with these substitutions:

|                     | Staging                                                                                                                                                             | Integration                                                                                                                                                         |
| ------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Platform API        | `https://api.us-east-1.stg0.rosa.devshift.org`                                                                                                                      | `https://api.us-east-1.int0.rosa.devshift.net`                                                                                                                      |
| Worker-node login   | `rh-aws-saml-login rosa-hyperfleet-stage-control/875294334413-rosa-hyperfleet-stage-admin`, then assume `rosa-seaplane-account-admin` in HCP account `673498377665` | `rh-aws-saml-login rosa-hyperfleet-int-control/527947548562-rosa-hyperfleet-int-admin`, then assume `rosa-seaplane-account-admin` in that environment's HCP account |
| Self-service shell  | `make stage-shell`                                                                                                                                                  | `make int-shell`                                                                                                                                                    |
| ZOA login           | `rh-aws-saml-login rosa-hyperfleet-stage-control/875294334413-rosa-seaplane-zoa-operator-stage`                                                                     | `rh-aws-saml-login rosa-hyperfleet-int-control/527947548562-rosa-seaplane-zoa-operator-int`                                                                         |
| ZOA role to request | `rosa-seaplane-zoa-operator-stage`                                                                                                                                  | `rosa-seaplane-zoa-operator-int`                                                                                                                                    |

On a request, set environment to `integration`. Grant seeding still uses table prefix `us-east-1`.

## Notes

- Ephemeral environments: [Development Environment](development-environment.md). Allowlist with `make ephemeral-post-account-shell ACCOUNT_ID=<account-id>`, then `make ephemeral-seed-authz-shell ACCOUNT_ID=<account-id>`. The cluster commands are the same; only `API_URL` changes.
- ZOA discovery flags, if central SSM is failing: [deployment discovery](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/guides/deployments-discovery.md).
