# Create a hosted cluster on staging

This guide describes how to provision a ROSA HCP cluster on staging with your own AWS account, and how to ask for access to its kube-apiserver.

You use your own AWS credentials and the `rosa` CLI. Enrollment is requested in Slack.

For the integration and development flow, including self-service enrollment, see [Provision a Hosted Cluster](hostedcluster-provisioning.md).

## Prerequisites

Use the AWS account where the worker nodes will run. Configure credentials the way you already access that account, then confirm them:

```bash
aws sts get-caller-identity
```

`Account` is the 12-digit account ID. `Arn` is the caller this guide uses for `rosa`. Keep those credentials for every `rosa` command below.

Install [Git](https://git-scm.com/book/en/v2/Getting-Started-Installing-Git), [jq](https://jqlang.org/download/), the [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html), [GNU make](https://www.gnu.org/software/make/), and [Go](https://go.dev/doc/install). On macOS, `xcode-select --install` provides `make`. Then build the `seaplane-v2` ROSA CLI. A system `rosa` binary talks to a different API.

```bash
git clone https://github.com/openshift/rosa.git
cd rosa
git checkout seaplane-v2
make rosa
```

Run the commands in this guide as `./bin/rosa` from that checkout. `make install` copies the binary to `$(go env GOPATH)/bin`.

## Allowlisting

This path is for Red Hat employees using a Red Hat-controlled AWS account. Enrollment is once per account. An account enrolled before the Cedar authorization rollout must be enrolled again.

Request enrollment below. Self-service enrollment is in [Provision a Hosted Cluster](hostedcluster-provisioning.md), for people who already follow that development flow.

Post in `#team-rosa-seaplane` and mention `@rrp-team-ic`. Include:

| Field          | What to send                                                                            |
| -------------- | --------------------------------------------------------------------------------------- |
| Environment    | `stage`                                                                                 |
| Region         | `us-east-1`                                                                             |
| AWS account ID | 12 digits from `aws sts get-caller-identity`                                            |
| Caller ARN     | The `Arn` from that command. `rosa` runs as this principal                              |
| Grants         | Enroll the account, then authorize this caller ARN. See [Authorization](#authorization) |

Whoever handles the request enrolls the account and attaches the policy below. Enrollment alone cannot create a cluster.

## Authorization

Enrollment records the AWS account. Each caller also needs a grant. Ask for `AllActions` on your staging account to manage OIDC configs, clusters, machine pools and other Seaplane resources. Leave off `PolicyAdmin`, which lets the caller grant or revoke access for others.

The [operator instructions](platform-api-authorization.md#seed-the-first-grants) explain how to grant access to the IAM user or role from `aws sts get-caller-identity`. A grant to the default `rosa-seaplane-account-admin` role does not cover an IAM user in the same account.

Wait for confirmation, then check that you are still using the same account and IAM user or role. An assumed role's session name can change.

## Create a cluster

```bash
API_URL=https://api.us-east-1.stg0.rosa.devshift.org
REGION=us-east-1

# 18 characters or fewer. The control-plane namespace is
# cluster-<uuid>-<name> and must fit in 63 characters.
CLUSTER_NAME=<pick-a-name>

./bin/rosa login --seaplane-url "$API_URL"
./bin/rosa whoami
./bin/rosa list clusters
```

`whoami` must show the enrolled account and expected caller. A successful `login` saves the API URL without checking resource permissions. If a list command returns `AUTH-002`, ask the operator to check enrollment. For `AUTHZ-DENIED-001`, send the operator the account and ARN from the same AWS profile so they can check the grant.

```bash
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
  --version quay.io/openshift-release-dev/ocp-release:5.0.0-multi
```

If create rejects that release image, ask in [Where to get help](#where-to-get-help) for the payload staging accepts. `$SUBNETS` is a comma-separated list. Pass one of those subnet IDs to the machine pool:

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

Wait until the cluster `STATE` is `Ready`. The `ID` column is the cluster UUID. Creating more than five hosted clusters in one account needs NAT gateway quota above the default of five.

## Kube-apiserver access

`rosa` does not return a kubeconfig for this API. When the cluster is `Ready` and you need the kube-apiserver, ask in `#team-rosa-seaplane` with the cluster name and cluster ID. Do not paste a kubeconfig into the channel.

Operators fulfill that request with the management-cluster trusted action `get_hosted_kubeconfig` (ROSAENG-76828) from a ZOA session. Creators do not install ZOA or request app-interface access. See the [ZOA operator workflow](https://github.com/openshift-online/rosa-seaplane-zoa/blob/main/docs/guides/operator-workflow.md).

## Cleanup

Clusters are deleted after **24 hours** by a platform cleanup job. To delete one sooner:

```bash
./bin/rosa delete cluster -c "$CLUSTER_NAME"
```

The CloudFormation stacks in your account are not deleted by that job or by `rosa delete cluster`. Wait until the cluster is gone, then remove the operator roles, the OIDC provider, and the network stack. Skip the stack delete to reuse the network for the next cluster with the same name.

```bash
./bin/rosa delete operator-roles --prefix "$CLUSTER_NAME"
./bin/rosa delete oidc-provider --oidc-config-id "$OIDC_ID"
aws cloudformation delete-stack --stack-name "$CLUSTER_NAME-vpc" --region "$REGION"
```

Admin force-cleanup is [Hosted Cluster Teardown](hostedcluster-teardown.md).

## Where to get help

`#team-rosa-seaplane`, mentioning `@rrp-team-ic`.

Include the environment (`stage`), region, AWS account ID, cluster name, cluster ID, the command, and the error text. Do not include kubeconfig contents, tokens, or cloud credentials.
