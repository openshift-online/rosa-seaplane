# Quick Start: creating a ROSA Seaplane HCP (integration/staging)

Create a hosted cluster in integration or staging using your AWS credentials. For a developer-owned ephemeral environment, see [Provision a Hosted Cluster](hostedcluster-provisioning.md).

## Prerequisites

> [!WARNING]
> For staging, use a Red Hat-controlled AWS account.

Use the AWS account where the worker nodes will run. Configure credentials the way you already access that account, then confirm them:

```bash
aws sts get-caller-identity
```

`Account` is the 12-digit account ID. `Arn` is the caller this guide uses for `rosa`. Keep those credentials for every `rosa` command below.

The commands below use `jq`, `awscurl`, and `oc`. Build the `seaplane-v2` ROSA CLI. A system `rosa` binary talks to a different API.

```bash
git clone https://github.com/openshift/rosa.git
cd rosa
git checkout seaplane-v2
make rosa
```

Run the commands in this guide as `./rosa` from that checkout.

## Request access

Post in `#team-rosa-seaplane` with the `Account` from `aws sts get-caller-identity`. For an IAM user, copy its `Arn`. If it shows an STS assumed-role session, use the full IAM role ARN from IAM, including any path, so the grant covers renewed sessions.

> @rosa-seaplane-team-ic Please enroll AWS account `<Account>` in `<integration or staging>` in `us-east-1` and grant `<IAM user or role ARN>` access to provision and log in to hosted clusters. I’m following this SOP: <https://github.com/openshift-online/rosa-seaplane/blob/main/docs/staging-hosted-cluster.md>.

If you want a candidate release, also ask the IC to enable `PrivateUpgradeChannels` for the account.

The account ID lets the Platform API accept requests from your account. The caller ARN tells Cedar which identity can manage your clusters. Continue once the IC confirms access.

> [!NOTE]
>
> <table><tr><td>
>
> <details>
> <summary>IC reference for integration and staging</summary>
>
> From the `rosa-seaplane` checkout, enroll the account using the target for the requested environment:
>
> - **Integration** — `make int-post-account-shell ACCOUNT_ID="$ACCOUNT_ID"`
> - **Staging** — `make stage-post-account-shell ACCOUNT_ID="$ACCOUNT_ID"`
>
> Grant the caller account-scoped access to manage clusters and machine pools, including `ClusterAuthenticate` for login. For approved account administrators only, the following targets also grant `PolicyAdmin`:
>
> - **Integration** — `make int-seed-authz-shell ACCOUNT_ID="$ACCOUNT_ID" CALLER_ARN="$CALLER_ARN"`
> - **Staging** — `make stage-seed-authz-shell ACCOUNT_ID="$ACCOUNT_ID" CALLER_ARN="$CALLER_ARN"`
>
> Use the approved caller ARN in either environment. An IAM role ARN covers sessions of that role.
>
> For a new worker account that needs candidate releases, open `make int-shell` or `make stage-shell` and run:
>
> ```bash
> ACCOUNT_ID="<worker-account-id>"
> awscurl --fail-with-body --service execute-api --region "$AWS_REGION" \
>   -X POST -H 'Content-Type: application/json' \
>   -d '{"metadata":{"name":"features"},"spec":{"featureSet":"Default","featureGates":{"PrivateUpgradeChannels":true}}}' \
>   "$API_URL/api/v0/account_feature_gates/$ACCOUNT_ID"
> ```
>
> </details>
>
> </td></tr></table>

## Create a cluster

Set `API_URL` for the environment where the IC enrolled your account. Then use the same commands for either environment.

| Environment | Run this assignment                                    |
| ----------- | ------------------------------------------------------ |
| Integration | `API_URL=https://api.us-east-1.int0.rosa.devshift.org` |
| Staging     | `API_URL=https://api.us-east-1.stg0.rosa.devshift.org` |

```bash
REGION=us-east-1

# 18 characters or fewer. The control-plane namespace is
# cluster-<uuid>-<name> and must fit in 63 characters.
CLUSTER_NAME=my-cluster

./rosa login --seaplane-url "$API_URL"
./rosa whoami
./rosa list clusters
```

Check that `whoami` shows the enrolled account and the IAM user or assumed role you requested.

List the channels available to your account with the same AWS credentials:

```bash
awscurl --fail-with-body --service execute-api --region "$REGION" -X GET "$API_URL/api/v0/channels" |
  jq -r '.items[].name'
```

Choose a release channel from the list and copy its name into `CHANNEL`.

```bash
CHANNEL="<channel-from-list>"

./rosa create oidc-config --managed --mode auto
./rosa list oidc-config
```

Copy the OIDC config ID from that list.

```bash
OIDC_ID="<oidc-config-id>"

./rosa create operator-roles --hosted-cp --oidc-config-id "$OIDC_ID" --mode auto --prefix "$CLUSTER_NAME"

./rosa create network \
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

./rosa create cluster \
  --cluster-name="$CLUSTER_NAME" -y \
  --region "$REGION" \
  --operator-roles-prefix "$CLUSTER_NAME" \
  --subnet-ids "$SUBNETS" \
  --hosted-cp \
  --compute-machine-type m5.xlarge \
  --oidc-config-id "$OIDC_ID" \
  --channel "$CHANNEL"
```

`$SUBNETS` is a comma-separated list. Pass one of those subnet IDs to the machine pool:

```bash
echo "$SUBNETS"
SUBNET_ID="<one-subnet-id>"

./rosa create machinepool \
  --cluster="$CLUSTER_NAME" \
  --name=workers \
  --replicas=2 \
  --instance-type=m5.xlarge \
  --subnet "$SUBNET_ID" \
  --region "$REGION"

./rosa list clusters
./rosa list machinepool -c "$CLUSTER_NAME"
```

Wait until the cluster `STATE` is `Ready`. The `ID` column shows the cluster UUID.

## Kube-apiserver access

Once the cluster is `Ready`, use the same AWS identity that created it. In regions with an AWS IAM login issuer, the creator has `cluster-admin` access.

```bash
./rosa create kubeconfig --cluster "$CLUSTER_NAME" > kubeconfig
oc --kubeconfig kubeconfig get nodes
```

## Cleanup

The platform deletes a cluster at its expiration timestamp. Both environments default to **24 hours** after creation when you omit the expiration. To delete one sooner:

```bash
./rosa delete cluster -c "$CLUSTER_NAME"
```

Customer AWS resources persist after cluster deletion. Wait until the cluster is gone, then remove the operator roles, the OIDC provider, and the network stack. Skip the stack delete to reuse the network for the next cluster with the same name.

```bash
./rosa delete operator-roles --prefix "$CLUSTER_NAME"
./rosa delete oidc-provider --oidc-config-id "$OIDC_ID"
aws cloudformation delete-stack --stack-name "$CLUSTER_NAME-vpc" --region "$REGION"
```

## Where to get help

`#team-rosa-seaplane`, mentioning `@rosa-seaplane-team-ic`.

Include the environment (integration or staging), region, AWS account ID, cluster name, cluster ID, the command, and the error text. Do not include kubeconfig contents, tokens, or cloud credentials.
