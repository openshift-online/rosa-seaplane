# Provision a Hosted Cluster

Use this developer guide to provision a hosted cluster against your environment’s regional Platform API. It includes self-service setup for ephemeral environments. Run environment Make targets from `rosa-seaplane` and provisioning commands from the `rosa` checkout. For user onboarding on integration or staging, follow the [quick start](staging-hosted-cluster.md).

## Prerequisites

Install Git, Go, make, the AWS CLI, jq, awscurl, and oc. Build the ROSA CLI from `seaplane-v2`:

```bash
git clone https://github.com/openshift/rosa.git
cd rosa
git checkout seaplane-v2
make rosa
```

`make rosa` builds `./rosa` in the checkout. Run the commands as `./rosa` from that checkout.

### Account Allowlisting

Enroll the AWS account where the workers will run, then grant the caller access. For your ephemeral environment, set `ENV_ID` to the environment ID and `ACCOUNT_ID` to the worker account ID:

```bash
make ephemeral-post-account-shell ID="$ENV_ID" ACCOUNT_ID="$ACCOUNT_ID"
make ephemeral-seed-authz-shell ID="$ENV_ID" ACCOUNT_ID="$ACCOUNT_ID"
```

The seed grants `AllActions` and `PolicyAdmin` to the default `rosa-seaplane-account-admin` role. For a different approved administrator, add `CALLER_ARN="<full-iam-arn>"` to the seed command. Include any IAM path so a user grant matches the exact ARN. For pathless users and roles, `USER_NAME` and `ROLE_NAME` also accept bare names. See [Seed the first grants](platform-api-authorization.md#seed-the-first-grants).

### Candidate channel access

For candidate releases, first seed the feature-gate management grant in the **regional cluster account**. Set `RC_ACCOUNT_ID` to the environment’s `rc_account_id` from the [development account configuration](development-environment.md#aws-account-setup). Then open the regional shell:

```bash
make ephemeral-seed-platform-feature-gate-shell ID="$ENV_ID" ACCOUNT_ID="$RC_ACCOUNT_ID"
make ephemeral-shell ID="$ENV_ID"
```

In that shell, enable `PrivateUpgradeChannels` for the new **worker account**:

```bash
ACCOUNT_ID="<worker-account-id>"
awscurl --fail-with-body --service execute-api --region "$AWS_REGION" \
  -X POST -H 'Content-Type: application/json' \
  -d '{"metadata":{"name":"features"},"spec":{"featureSet":"Default","featureGates":{"PrivateUpgradeChannels":true}}}' \
  "$API_URL/api/v0/account_feature_gates/$ACCOUNT_ID"
```

## Set Up

In the `rosa` checkout, use your worker account credentials and the environment’s API URL and region. The regional shell displays both values when it opens.

```bash
# Verify you are using the correct AWS account — this is where worker nodes
# will be created. You can use a profile, environment variables, etc.
aws sts get-caller-identity

API_URL="<regional-api-url>"
REGION="<aws-region>"
# Use 18 characters or fewer.
CLUSTER_NAME=my-cluster
```

## Create a Cluster using ROSA CLI

List the channels available to your account:

```bash
awscurl --fail-with-body --service execute-api --region "$REGION" -X GET "$API_URL/api/v0/channels" |
  jq -r '.items[].name'
```

If you want a candidate channel and it is missing, check [candidate channel access](#candidate-channel-access) for the worker account. Choose a release channel from the list and copy its name into `CHANNEL`.

```bash
CHANNEL="<channel-from-list>"

./rosa login --seaplane-url "$API_URL"
./rosa whoami
./rosa list clusters

./rosa create oidc-config --managed --mode auto
./rosa list oidc-config
```

Confirm `rosa whoami` shows the enrolled account and caller ARN, then copy the OIDC config ID from the list.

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

Choose one subnet ID from `$SUBNETS` for the machine pool.

```bash
echo "$SUBNETS"
SUBNET_ID="<one-subnet-id>"
./rosa create machinepool --cluster="$CLUSTER_NAME" --name=workers --replicas=2 --instance-type=m5.xlarge --subnet "$SUBNET_ID" --region "$REGION"

./rosa list clusters
./rosa list machinepool -c "$CLUSTER_NAME"
```

## Access the Cluster with AWS IAM

Once the cluster is `Ready`, use the same AWS identity that created it. In regions with an AWS IAM login issuer, the creator has `cluster-admin` access.

```bash
./rosa create kubeconfig --cluster "$CLUSTER_NAME" > kubeconfig
oc --kubeconfig kubeconfig get nodes
```

The kubeconfig runs `rosa create token` using your AWS credentials. The caller needs `ClusterAuthenticate`, which the seed’s `AllActions` policy includes. See [AWS IAM hosted cluster authentication](design/aws-iam-hosted-cluster-authentication.md).

## Cleanup

The platform deletes a cluster when it reaches its expiration timestamp. Delete yours sooner if needed:

```bash
./rosa delete cluster -c "$CLUSTER_NAME"
```

Customer AWS resources persist after cluster deletion. After the cluster is gone, remove the operator roles, OIDC provider, and network stack if you no longer need them. Keep the stack if you plan to reuse the network.

```bash
./rosa delete operator-roles --prefix "$CLUSTER_NAME"
./rosa delete oidc-provider --oidc-config-id "$OIDC_ID"
aws cloudformation delete-stack --stack-name "$CLUSTER_NAME-vpc" --region "$REGION"
```

## Notes

- If you create more than 5 hosted clusters, ensure your AWS account has sufficient NAT gateway quota (default limit is 5).
- For ephemeral environment setup, see [Development Environment](development-environment.md).
- For admin teardown procedures, see [Hosted Cluster Teardown](hostedcluster-teardown.md).
- For assistance, mention `@rosa-seaplane-team-ic` in `#team-rosa-seaplane`. Include the environment, region, AWS account ID, cluster name or ID, command, and error text. Keep kubeconfigs, tokens, and cloud credentials out of Slack.
