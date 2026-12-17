# ROSA HCP billing for Seaplane

**Status:** Proposed design for greenfield AWS Marketplace clusters · 2026-12-17

Seaplane owns the association between a HostedCluster and the AWS account
responsible for its usage. Red Hat IT (RHIT) supplies Marketplace purchase
information, HyperShift reports usage, and Subscription Watch (SubWatch)
applies private offers and remits billable usage to AWS Marketplace.

Each region must be able to provision, meter, and retire clusters without
Account Management Service (AMS) APIs, data, metrics, or cluster registration.
Existing clusters must continue operating during an outage of a commercial
service. The regional system retains usage and attribution for reconciliation.

Each environment runs a dedicated subscription synchronizer in its **control
account**. It consumes RHIT Kafka events, verifies purchases with RHIT, and
writes payer eligibility to a **DynamoDB Global Table**. Each region reads
its local replica when admitting clusters.
This keeps Kafka and RHIT calls out of the regional provisioning path.

## Three distinct billing records

| Record                         | Authority                       | Purpose                                                                                                                  |
| ------------------------------ | ------------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| Marketplace subscription       | RHIT                            | Establish which AWS payer has purchased HCP for which external Red Hat organization, and when it is eligible.            |
| Cluster billing binding        | Regional `seaplane-db`          | Identify the single payer responsible for a HostedCluster during a given interval. One purchase can cover many clusters. |
| Contract and accumulated usage | Commercial systems and SubWatch | Apply included usage across the contract's scope, including other regions and existing ROSA clusters where applicable.   |

A pay-as-you-go customer needs a valid Marketplace purchase and a binding even
when there is no private offer. Regions publish usage before deductions. They
do not maintain separate monthly allowances, price usage, or submit charges.

## Proposed data flow

```mermaid
flowchart LR
    subgraph RHIT["External Red Hat IT services"]
        Purchases[Subscription and Entitlements APIs]
        Kafka[Subscription Kafka topic]
    end
    subgraph Shared["Environment control account"]
        Sync[Subscription synchronizer]
        Queue[Regional attribution queues] --> Publisher[Central Billing Publisher]
    end
    Kafka -->|Subscription changes| Sync
    Sync -->|Query current purchases| Purchases
    Purchases -->|Verified purchase data| Sync
    Sync -->|Verified eligibility| Table[DynamoDB Global Table]
    Table -->|Asynchronous replication| Replica
    subgraph Region["Each Seaplane region"]
        Replica[Local DynamoDB replica] -->|Read-only eligibility| API
        subgraph RC["Regional Cluster"]
            API[Platform API] -->|Validated payer and org| Binding[Billing binding in seaplane-db]
            Binding --> Operator[Seaplane Operator]
            Binding -->|Read-only cluster bindings| Collector[Regional Metadata Collector]
        end
        Operator --> HC[HostedCluster and NodePools]
        HC --> HO[HyperShift Operator]
        HO -->|hypershift_cluster_vcpus| Obs[Management cluster observability]
    end
    Collector -->|Subscription metadata only| Queue
    Publisher -->|Subscription series| TEL[Telemeter]
    Obs -->|vCPU telemetry| TEL
    TEL -->|Hourly usage and subscription series| SW[SubWatch]
    SW --> AWS[AWS Marketplace]
```

Two streams meet at SubWatch: **what was consumed** and **who pays**. The join
key is `_id`, the UUID from `HostedCluster.spec.clusterID`. A binding alone
does not constitute consumption. Usage without a unique matching binding is
an attribution error.

## Existing managed HCP flow

The following source review supplements _ROSA HCP Billing_ and _Telemetry and
Cluster Registration_. It identifies the behaviors Seaplane needs from the
existing AMS and Clusters Service (CS) flow.

1. **Discover purchases.** The scheduled [Marketplace reconciler](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/cmd/account-manager/jobs/rh_marketplace_quota_reconciler.go#L107-L137)
   and [subscription event consumer](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/pkg/consumers/subscription/subscription_message_processor.go#L461-L550)
   use [RHIT Subscription search](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/pkg/client/rhit/subscription.go#L69-L136).
   They request matching products and external references, check effective
   dates, and associate purchased SKUs with the AWS account from
   [`externalReferences.awsMarketplace.customerAccountID`](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/pkg/client/rhit/cloud_account.go#L14-L18).
   The external organization is `webCustomerId`. Events trigger a fresh read.
2. **Enrich known accounts.** The [Entitlements gateway client](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/pkg/client/rhit/entitlements.go#L98-L134)
   sends `POST partnerSubscriptions` with `rhAccountId` populated from
   **`org.ExternalID`** and `customerAwsAccountId` from the known cloud account.
   [Contract processing](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/pkg/services/entitlements.go#L28-L100)
   filters for `SUBSCRIBED` and contract versions without an end date, using
   subscription entitlement dates for coverage. This flow already knows the
   Red Hat org. It does not establish an AWS-only reverse lookup.
3. **Validate the payer.** [Cluster authorization](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/pkg/services/cluster_authorization.go#L1088-L1209)
   requires AWS Marketplace for HCP. For a supplied payer it checks provider,
   org membership, and purchased SKU eligibility. The generic AMS validator
   accepts an empty payer for historical compatibility with other offerings.
   Seaplane requires an explicit billing account from its first release. AMS uses
   quota rules to match SKUs to resources; quota consumption does not measure usage.
4. **Bind identity during provisioning.** CS [supplies the payer on the cluster resource](https://github.com/openshift-online/rosa-clusters-service/blob/b43021d3c78b6cd53cafa77d1a282e3531c59310/pkg/auth/aws/aws_resource_payload_creator.go#L116-L132).
   AMS [records deployment and billing accounts separately](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/pkg/services/cluster_authorization.go#L425-L535)
   and creates a managed MOA subscription as `Reserved`. CS [sets it Active with the external cluster ID](https://github.com/openshift-online/rosa-clusters-service/blob/b43021d3c78b6cd53cafa77d1a282e3531c59310/pkg/controller/manifestwork/manifestwork_controller.go#L380-L397)
   during installation. Guest telemetry registration is not required to create this association.
5. **Publish attribution.** [AMS labels](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/pkg/services/prometheus_label.go#L293-L457)
   use `external_cluster_id` as `_id` and lowercase the plan ID. The query
   includes active subscriptions and some recent records, excluding archived
   and deprovisioned ones. Neither HCP billing dimension below uses
   `ocm_subscription_resource` or reserved-status metrics.

## Kafka and subscription discovery

**Kafka triggers reconciliation. The Subscription Synchronizer uses RHIT REST
APIs to verify which AWS accounts are eligible to pay for HCP.** The
[Kafka event schema reviewed in AMS](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/pkg/client/kafka/subscription/subscription-data-v1.0.json)
includes the subscription number, customer ID, SKU, and effective dates, but
omits the AWS payer account ID and Marketplace contract dimensions.

For each relevant change, the control-account synchronizer:

1. **Reads the Kafka event** to identify the external Red Hat organization
   (`payload.customerId`) and affected product (`payload.product.sku`).
2. **Queries the RHIT Subscription REST API** for the organization's current
   HCP purchases and resolves each AWS payer from
   `externalReferences.awsMarketplace.customerAccountID`.
3. **Queries the RHIT Entitlements REST API** via `POST partnerSubscriptions`
   with the external org ID and AWS payer ID to retrieve partner subscription
   status and any private-offer dimensions.
4. **Writes verified eligibility to the DynamoDB Global Table** for regional
   admission checks. A Kafka event alone cannot grant or revoke eligibility.

The [AMS Kafka documentation](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/docs/kafka_consumers.md)
names `platform.rhit.subscription.canonical`. The [subscription adapter](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/pkg/client/kafka/subscription/subscription_consumer.go#L87-L108)
places the event SKU in `ActiveSKUs` without verifying that the purchase is
active. The [Marketplace handler](https://github.com/openshift-online/rosa-account-manager-service/blob/5559492a18a524dfa79552707d947666ef5e1955/pkg/consumers/subscription/subscription_message_processor.go#L217-L235)
refreshes all monitored Marketplace SKUs for that org when one matches.

For example, when an organization cancels one of two HCP purchases, the event
identifies the organization to refresh. The reconciler reads current purchases
and AWS references from RHIT to determine which payer remains eligible. The
event itself neither authorizes a deployment account to use that payer nor
identifies a HostedCluster.

The synchronizer uses one Kafka consumer group per environment. Its workers
durably schedule refreshes by external org and combine repeated notifications.
Each refresh reads current RHIT state, so replaying a delayed event does not
reapply an old purchase. A baseline RHIT import covers purchases that predate
Kafka retention. Periodic reconciliation repairs missed events and refreshes
unchanged purchases before their verification expires. A new region joins by
adding a table replica; it does not need to replay Kafka or query RHIT.

SubWatch has its own [IT subscription Kafka consumer](https://github.com/RedHatInsights/rhsm-subscriptions/blob/3622f76bfbd19998f0972723112b6bc512f21a8f/swatch-contracts/src/main/java/com/redhat/swatch/contract/service/SubscriptionKafkaMessageConsumer.java)
for commercial subscription synchronization. Its [configured topic](https://github.com/RedHatInsights/rhsm-subscriptions/blob/3622f76bfbd19998f0972723112b6bc512f21a8f/swatch-contracts/src/main/resources/application.properties)
differs from the AMS documentation. Seaplane still supplies usage and per-cluster
attribution through the metering path; it does not publish purchases to SubWatch.

## Control account deployment and recovery

**Centralizing subscription synchronization lets Seaplane regions operate
independently of RHIT integration changes.** Only the synchronizer consumes
RHIT Kafka events, queries the Subscription and Entitlements APIs, and writes
verified eligibility to the DynamoDB Global Table. If RHIT changes an event
schema or REST API, the team can update and deploy the synchronizer once
while keeping the eligibility format that regional services already use.

During an update or a failed refresh, the synchronizer preserves the last
verified records and their original verification times. Regions can admit
clusters immediately using valid, sufficiently fresh data from their local
replicas. Only requests that need new or refreshed evidence wait for
synchronization. Existing clusters continue operating and reporting billing
metadata from their persisted regional bindings.

The subscription synchronizer is deployed independently of customer-serving
regional clusters. A regional cluster upgrade or retirement does not interrupt
subscription updates for other regions. The runtime is still open:

- **Amazon ECS on AWS Fargate** can run long-lived Kafka consumers and
  reconciliation workers across availability zones without managing hosts.
- **A Kubernetes Deployment on Amazon EKS** can reuse Helm, GitOps, and
  Kubernetes monitoring if the control account has a shared cluster. A
  dedicated cluster would add operational overhead.
- **AWS Lambda with a Kafka event source mapping** can process subscription
  changes in batches. Periodic reconciliation would run separately on a
  schedule. This option depends on broker connectivity, supported authentication,
  and whether refresh work can be split into bounded invocations.

Within the writer region, consumer group rebalancing lets healthy workers
take over Kafka partitions. Work already acknowledged to Kafka must also be
recoverable from durable storage. A full region outage requires a separate
recovery procedure: disable the old writer, start the synchronizer in the
recovery region, and reconcile pending work against RHIT. Regional clusters
do not need standby consumers.

## Shared eligibility and regional reads

The Global Table holds a read model of RHIT eligibility. This follows the
[planned ROSA Global State pattern](design/c4/model/people-external.dsl)
for account data. The synchronizer writes through one designated region.
Regional services have read-only access to their local replicas. The table
contains only the information needed to decide eligibility; cluster bindings,
usage, and private-offer balances stay with their respective owners.

| Item field                                                   | Purpose                                                                                                              |
| ------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------- |
| `PK = AWS#<payer-account-id>`, `SK = PRODUCT#<product-code>` | Point lookup for the requested payer and HCP product, preserving leading zeros in AWS IDs.                           |
| `externalOrgId`, `status`, `validFrom`, `validUntil`         | Verified org and effective eligibility interval. Conflicting orgs produce an ambiguous result that blocks admission. |
| `purchaseRefs`, `revision`, `verifiedAt`                     | Evidence for the decision, update ordering, and time of the last complete RHIT verification.                         |

Keep each payer/product decision in one item so an admission read cannot mix
fields from separate updates. The synchronizer considers all applicable
purchases before revoking eligibility. It writes an explicit revoked state
when coverage ends, and preserves the prior verification time on failed or
partial reads. Conditional writes in the writer region reject older refreshes.
Failover requires stopping the old writer before enabling a replacement.

With asynchronous replication, a recent activation or revocation can reach
regions at different times. Admission checks the local item's status, org,
effective dates, and maximum verification age. Missing or stale evidence
leaves admission pending; confirmed revocation blocks it. A fresh replica
can still briefly show a revoked purchase as active. The acceptable delay
must account for event delivery, RHIT refresh, and replication. If the writer
is unavailable, regions can admit against still-valid evidence until it ages
out. Existing metering and deletion use the persisted regional binding.

## Regional identity and lifecycle

**Every HCP cluster creation request must specify an AWS billing account ID**,
even when the deployment account pays for itself. The Platform API rejects
missing, empty, or malformed IDs before looking up eligibility or creating a
Cluster. It never defaults the payer to the caller's account.

The Platform API derives the deployment account from authenticated AWS context.
Verified onboarding must link that owner to an external Red Hat organization.
The selected payer must have an active HCP purchase for that organization.
Initially, only same-account billing is allowed. A different payer requires
verified delegation before it can be supported.

The service-owned binding stores the regional Cluster UID, immutable HC UUID,
deployment account, payer, external RH org, product, support level, eligibility
item key and revision used at admission, and effective interval. Later table
updates do not rewrite historical attribution. The HC UUID survives retries,
management cluster moves, and recovery. Neither `InfraID`, the cluster name,
nor the management cluster ID is a substitute. A recreated cluster gets a new UUID.

| State    | Meaning                                                                                                             |
| -------- | ------------------------------------------------------------------------------------------------------------------- |
| Pending  | Eligibility or identity unresolved. Initial Cluster and NodePool provisioning waits.                                |
| Bound    | Verified payer and UUID persisted. Initial provisioning may proceed.                                                |
| Metering | Attribution is available for the agreed usage interval. Actual charges depend on measurements and coverage.         |
| Closed   | Live publication ends at the agreed cutoff. Historical attribution remains available for late data and corrections. |

A failed installation may close without usage. Deletion must work during RHIT
outages. Confirmed revocation blocks new admission and sends disputed usage for
resolution without reassigning the payer. Payer changes are outside the initial
scope: both metadata versions could match the same one-hour query window.

### Cluster creation and billing association

```mermaid
sequenceDiagram
    actor Customer
    participant API as Platform API
    participant DDB as Local DynamoDB replica
    participant DB as seaplane-db
    participant Operator as Seaplane Operator
    participant Collector as Regional Metadata Collector
    participant Queue as SQS
    participant Publisher as Central Billing Publisher
    participant TEL as Telemeter

    Customer->>API: Create cluster with required AWS billing account ID
    API->>API: Resolve deployment account from AWS identity
    break Missing or invalid billing account ID
        API-->>Customer: Reject request before eligibility lookup
    end
    API->>DDB: Look up payer eligibility for HCP
    DDB-->>API: External RH org, status, dates, revision and verification time
    API->>API: Verify org linkage, payer authority and eligibility
    alt Missing or stale eligibility record
        API-->>Customer: Verification pending
    else Ineligible or unauthorized payer
        API-->>Customer: Reject creation
    else Verified payer
        API->>DB: Create Cluster with validated billing snapshot
        DB-->>API: Assigned Cluster UID
        API-->>Customer: Cluster creation accepted
        DB-->>Operator: Cluster observed for reconciliation
        Operator->>DB: Ensure ClusterBilling binds Cluster UID and HostedCluster UUID to the snapshot
        DB-->>Operator: Binding persisted
        Operator->>Operator: Allow provisioning after all admission checks pass
        loop Each metadata interval while metering
            Collector->>DB: Read effective billing binding
            DB-->>Collector: HostedCluster UUID, payer, external org and revision
            Collector->>Queue: Send timestamped subscription metadata
            Queue-->>Collector: Enqueue confirmed
            Publisher->>Queue: Poll for metadata
            Queue-->>Publisher: Subscription record
            Publisher->>TEL: Publish ocm_subscription with HostedCluster UUID as _id
            TEL-->>Publisher: Sample accepted
            Publisher->>Queue: Delete acknowledged message
        end
    end
```

The operator retries the binding step using the same Cluster UID and HostedCluster
UUID. Cluster and NodePool provisioning wait until the binding is durable.
Publication runs asynchronously. The HyperShift Operator exposes vCPU
measurements with the same `_id`, and the management cluster observability
stack forwards them independently of this sequence.

## Proposed billing lifecycle for existing clusters

**For Business Unit review:** When a payer loses its last eligible HCP
purchase, block new cluster creation for that payer and give existing
customers time to restore eligibility. The proposed first release keeps
running workloads available and escalates unresolved cases for review.
Automatic suspension or deletion requires an explicit business decision.

| Event                                                                                            | Proposed customer impact                                                                                                    |
| ------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------- |
| Private offer expires or its allowance runs out, but the Marketplace subscription remains active | Clusters continue running. SubWatch applies the remaining commercial terms, including pay-as-you-go rates where applicable. |
| One purchase ends but another still covers the same payer, product, and organization             | No interruption or grace period.                                                                                            |
| RHIT confirms that the last eligible purchase expired, was canceled, or was unlinked             | Block new clusters for that payer. Notify the customer and start a grace period for affected clusters.                      |
| Eligibility cannot be verified because data is stale, missing, or unavailable                    | Leave new admission pending. Do not start or escalate enforcement against existing clusters.                                |

```mermaid
stateDiagram-v2
    [*] --> Active
    Active --> GracePeriod: Confirmed loss of eligibility
    GracePeriod --> Active: Eligibility restored
    GracePeriod --> Restricted: Deadline passed and ineligibility reconfirmed
    Restricted --> Active: Eligibility restored
    Restricted --> BusinessReview: Still unresolved after final notice
    BusinessReview --> Active: Eligibility restored
```

During **GracePeriod**, existing clusters operate normally. The customer
receives the affected cluster IDs, the deadline, and instructions to restore
the subscription. During **Restricted**, the proposal is to block new
NodePools and capacity increases while allowing repairs, security updates,
scale-down, and customer-requested deletion. Customers retain the ability
to delete clusters throughout the lifecycle.

The Seaplane Operator periodically checks each binding against the local
DynamoDB replica. It records the billing condition, effective loss date,
notification history, and deadline separately from the cluster's operational
state and the binding's metering interval. Repeated events do not restart the
grace period. A verified renewal for the same payer clears restrictions.

HyperShift continues reporting usage while the cluster runs. Preserve the
original payer and flag usage after the effective loss date for reconciliation.
Reporting usage alone does not authorize a Marketplace charge.

### Decisions for the Business Unit

1. **Timing:** How long is the grace period? Does it start at expiration,
   confirmation, or customer notification?
2. **Communication:** Who receives notices, through which channels, and
   how often? Who owns unresolved cases?
3. **Restrictions:** Should limits include autoscaling? Which operations
   must remain available to maintain service commitments?
4. **Final action:** Should clusters remain restricted, be suspended, or be
   deprovisioned? What notice, approval, and data recovery options are required?
5. **Charges:** With Finance and SubWatch, determine which post-expiration
   intervals can be billed, who covers any gap, and how renewal affects it.

## Subscription metadata publication

The Regional Metadata Collector reads active billing bindings from
`seaplane-db` and sends timestamped snapshots to a control-account SQS queue
for its region. Each record includes the HostedCluster UUID, source region,
payer, external RH org, product, support level, and binding revision.
The collector needs no Thanos, DynamoDB, Kafka, or RHIT access.

The Central Billing Publisher converts each snapshot into a subscription
series for Telemeter. It preserves the observation time and recorded payer
on retries. SubWatch looks back one hour for metadata, so a creation event
alone is insufficient. Send an initial snapshot when metering begins and
refresh it throughout the binding's effective interval. Stop at closure.
Only subscription metadata passes through the queue and publisher.

## Metering and attribution contract

The [HyperShift collector](https://github.com/openshift/hypershift/blob/e46e565e354eeeb97acb097998d8642e08d3f298/hypershift-operator/controllers/nodepool/metrics/metrics.go#L384-L448)
uses NodePool **status** replicas and per-instance vCPUs. The
[Telemeter rules](https://github.com/openshift/telemeter/blob/70d502c8e8cbdb08f8c1215b65e88fa3ede14b16/jsonnet/telemeter/rules.libsonnet#L347-L466)
consume `hostedcluster:hypershift_cluster_vcpus:max`. Forwarding only the raw
`hypershift_cluster_vcpus` gauge does not establish that this intermediate
series exists. The following reflects the linked revisions, not a verified
production deployment.

| AWS dimension    | Input in [SubWatch ROSA configuration](https://github.com/RedHatInsights/rhsm-subscriptions/blob/3622f76bfbd19998f0972723112b6bc512f21a8f/swatch-product-configuration/src/main/resources/subscription_configs/OpenShift/rosa.yaml) | Conversion                                                                                                                      |
| ---------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------- |
| `control_plane`  | `cluster:usage:workload:capacity_physical_instance_hours`                                                                                                                                                                           | Factor 1. Telemeter also defines the equivalent `cluster:usage:control_plane:instance_hours` during a rename. Consume only one. |
| `four_vcpu_hour` | `rosa:cluster:vcpu_hours`                                                                                                                                                                                                           | Factor 0.25 applied by SubWatch. Seaplane sends unscaled usage.                                                                 |

Telemeter normalizes five-minute evaluations over an hour. The HCP control
plane branch counts positive samples; another branch can take precedence if
guest data is present. A single positive scrape does not imply a full hour.

[SubWatch queries](https://github.com/RedHatInsights/rhsm-subscriptions/blob/3622f76bfbd19998f0972723112b6bc512f21a8f/swatch-metrics/src/main/resources/application.properties#L142-L151)
discover organizations using `external_organization` and join on `_id` over a
one-hour metadata window. The worker query filters `support`; the control
plane query requires `billing_model="marketplace"`. The
[event mapper](https://github.com/RedHatInsights/rhsm-subscriptions/blob/3622f76bfbd19998f0972723112b6bc512f21a8f/swatch-metrics/src/main/java/com/redhat/swatch/metrics/service/PrometheusMeteringController.java#L219-L333)
reads `billing_marketplace_account` for AWS. Candidate compatibility view for a
Premium HCP cluster, generated solely from the regional binding:

```promql
ocm_subscription{_id="<hc-uuid>",external_organization="<external-org>",product="moa-hostedcontrolplane",support="Premium",billing_model="marketplace",billing_marketplace="aws",billing_marketplace_account="<payer>",metered_by_rh="true"} 1
```

This view would reuse the metric schema without depending on AMS. A dedicated
Seaplane metric instead requires SubWatch selectors for both org discovery and
usage. Other consumers may require `cloud_account_id`, `managed`, or `usage`.
Do not fabricate AMS identifiers. Only the binding publisher supplies payer
metadata. Usage must match the reporting management cluster's assigned UUIDs.
Multiple matching publishers can duplicate control plane results or cause the
worker query's `topk` to select an arbitrary payer.

## Thanos Ruler in Seaplane

Seaplane already uses [Thanos Ruler](../argocd/config/regional-cluster/thanos/templates/ruler.yaml)
on the Regional Cluster to evaluate [recording and alerting rules](adding-alerting-rules.md)
against Thanos Query. A single regional rule can use metrics from all management
clusters in that region. For example, Ruler records
[`hcp:hostedcluster_available`](../argocd/config/regional-cluster/alerting-rules/templates/hcp-state.yaml)
and [alerts when a management cluster stops sending metrics](../argocd/config/regional-cluster/alerting-rules/templates/remote-write-health.yaml).
The [chart defaults](../argocd/config/regional-cluster/thanos/values.yaml)
configure two stateful replicas, a one-minute evaluation interval, and 48 hours
of local retention.

For billing, the existing Ruler could alert when a HostedCluster is missing
vCPU measurements and record `hostedcluster:hypershift_cluster_vcpus:max` if
the region needs to produce that series. The current configuration stores
rule results regionally. It does not forward them to the SubWatch query backend.

## Alternative: publish subscription metadata regionally

For discussion, a Billing Metadata Exporter in each Regional Cluster could
expose binding snapshots for regional Prometheus to scrape and forward to
Telemeter. This avoids a shared publisher outage but requires every region
to manage metadata delivery and authentication. Choose one metadata path per
cluster. HyperShift telemetry follows the same independent path in either case.

## Transport options for centralized metadata

| Option                     | When it fits                                                                                                             |
| -------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| SQS per source region      | Starting point for one publisher. Separate queues isolate regional backlogs, retries, and dead-letter handling.          |
| SNS with SQS subscriptions | Independent consumers, such as billing and audit, each need a copy of every record.                                      |
| Kafka                      | Consumers need replay within the retention window. Use a dedicated binding topic separate from RHIT subscription events. |

### What would decide the trade-off?

- **Recovery:** A collector checkpoints after durable enqueue. The publisher
  acknowledges a message after Telemeter accepts its metadata sample. Deduplicate
  retries using the HostedCluster UUID, binding revision, and original timestamp.
- **Late data:** Delay metadata across an hourly boundary while HyperShift
  continues reporting. Verify whether SubWatch can recover the missed join
  after replay. Agree on a correction path for late windows.
- **Operational cost:** Compare per-region metering access with the cost of
  running collectors and a shared publisher. Measure queue age and catch-up
  time per region against the billing deadline during a publisher outage.

## Delivery and failure handling

[Management cluster Prometheus](../argocd/config/management-cluster/monitoring/values.yaml)
writes via the [SigV4 proxy](design/mc-metrics-remote-write.md);
[regional Prometheus](../argocd/config/regional-cluster/monitoring/values.yaml)
writes to regional Thanos. These paths do not demonstrate delivery to SubWatch.
The preferred destination is the existing query backend through an independent
service identity. The documented Telemeter `/authorize` flow calls OCM
registration on initial authorization and renewal. If independent ingress is
unavailable, SubWatch needs an agreed separate source for both streams and
equivalent recording rules.

Regional delivery preserves original timestamps, binding revisions, and
checkpoints. Replay is limited to agreed correction windows. Independent
regional inventory provides the denominator for fleet coverage so missing
metadata cannot hide missing usage. Reconciliation tracks both dimensions,
duplicate or missing joins, delivery lag, and unresolved cluster intervals.
`-1` and `hypershift_cluster_vcpus_computation_error` indicate an unknown
measurement, distinct from zero workers or an absent series. Invalid values
must never reduce valid usage.

## Open decisions

| Owner                         | Decision                                                                                                                                                                 |
| ----------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| RHIT / Marketplace onboarding | How does an authenticated AWS owner obtain its verified external RH org? Can the gateway provide complete purchase eligibility, or is Subscription search also required? |
| Platform                      | Which control account runtime and recovery region meet RHIT connectivity and freshness requirements? Who owns the Global Table and where may payer data replicate?       |
| Product / Seaplane API        | Which environments support Marketplace billing, delegated payers, and what eligibility freshness and revocation policies apply?                                          |
| Observability / Telemeter     | Where is the intermediate vCPU series produced? Which independent ingress supports renewal, deduplication, and historical delivery?                                      |
| SubWatch / Finance            | Confirm deployed labels and rules, first and final eligible windows, zero workers, private-offer units and scope, and replay deadlines.                                  |
