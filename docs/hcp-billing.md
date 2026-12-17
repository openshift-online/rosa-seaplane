# ROSA HCP billing for Seaplane

**Status:** Proposed design for greenfield AWS Marketplace clusters · 2026-12-28

Seaplane owns the association between a HostedCluster and the AWS account
responsible for its usage. Red Hat IT (RHIT) supplies Marketplace purchase
information, HyperShift reports usage, and Subscription Watch (SubWatch)
applies private offers and remits billable usage to AWS Marketplace.

Each region provisions, meters, and retires its own clusters. Existing clusters
must continue operating during an outage of a commercial service. The regional
system retains usage and attribution for reconciliation.

Each environment selects one **lead region** to run the Subscription
Synchronizer. It consumes RHIT Kafka topics, reconciles customer subscriptions
and entitlements with RHIT, and writes payer eligibility to a **DynamoDB
Global Table**. Every region reads its local replica when admitting clusters.

The RHOBS cell on each Regional Cluster (RC) pushes both metering and
correlation metrics directly to Telemeter. The `ocm_subscription` correlation
metric uses the label `Seaplane="true"` to identify Seaplane clusters.

## Three distinct billing records

| Record                         | Authority                       | Purpose                                                                                                                  |
| ------------------------------ | ------------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| Marketplace subscription       | RHIT                            | Establish which AWS payer has purchased HCP for which external Red Hat organization, and when it is eligible.            |
| Cluster billing binding        | Regional `seaplane-db`          | Identify the single payer responsible for a HostedCluster during a given interval. One purchase can cover many clusters. |
| Contract and accumulated usage | Commercial systems and SubWatch | Apply included usage across all clusters and regions covered by the contract.                                            |

A pay-as-you-go customer needs a valid Marketplace purchase and a binding even
when there is no private offer. Regions publish usage before deductions. They
do not maintain separate monthly allowances, price usage, or submit charges.

## Proposed data flow

```mermaid
flowchart LR
    subgraph RHIT["External Red Hat IT services"]
        Purchases[Subscription and Entitlements APIs]
        Kafka[RHIT Kafka topics]
    end
    subgraph Shared["Configured lead region only"]
        Sync[Subscription synchronizer]
    end
    Kafka -->|Reconciliation triggers| Sync
    Sync -->|Query current purchases| Purchases
    Purchases -->|Verified purchase data| Sync
    Sync -->|Verified eligibility| Table[DynamoDB Global Table]
    Table -->|Asynchronous replication| Replica
    subgraph Region["Every Seaplane region, including the lead"]
        Replica[Local DynamoDB replica] -->|Read-only eligibility| API
        subgraph RC["Regional Cluster"]
            API[Platform API] -->|Validated billing snapshot| DB[Cluster in seaplane-db]
            DB --> Operator[Seaplane Operator]
            Operator -->|Bind HostedCluster UUID to payer| Binding[ClusterBilling in seaplane-db]
            Binding -->|Read-only cluster bindings| Exporter[Billing Metadata Exporter]
            Exporter -->|ocm_subscription| RHOBS[Regional RHOBS cell]
        end
        Operator --> HC[HostedCluster and NodePools]
        HC --> HO[HyperShift Operator]
        HO -->|hypershift_cluster_vcpus| Obs[Management cluster observability]
        Obs -->|Metering| RHOBS
    end
    RHOBS -->|Metering and correlation| TEL[Telemeter]
    TEL -->|Hourly usage and subscription series| SW[SubWatch]
    SW --> AWS[AWS Marketplace]
```

Two streams meet at SubWatch: **what was consumed** and **who pays**. The join
key is `_id`, the UUID from `HostedCluster.spec.clusterID`. A binding alone
does not constitute consumption. Usage without a unique matching binding is
an attribution error.

## Kafka and subscription discovery

See the [Subscription Synchronizer design](hcp-billing-synchronizer-design.md)
for Kafka event handling, REST request and response examples, DynamoDB field
mappings, and the criteria for using the Entitlement Gateway alone.

**Kafka triggers reconciliation. The Subscription Synchronizer uses RHIT REST
APIs to verify which AWS accounts are eligible to pay for HCP.** The RHIT
subscription event includes the subscription number, customer ID, SKU, and
effective dates, but omits the AWS payer account ID and Marketplace contract
dimensions.

The lead-region synchronizer consumes the configured RHIT Kafka topics to
reconcile customer subscriptions and entitlements. For a subscription event it:

1. **Reads the Kafka event** to identify the external Red Hat organization
   (`payload.customerId`) and affected product (`payload.product.sku`).
2. **Queries the RHIT Subscription REST API** for all HCP purchases for that
   organization (`webCustomerId`), checks effective dates, and resolves each AWS payer from
   `externalReferences.awsMarketplace.customerAccountID`.
3. **Queries the RHIT Entitlements REST API** via `POST partnerSubscriptions`
   with the external org ID (`rhAccountId`) and AWS payer ID
   (`customerAwsAccountId`) to retrieve partner subscription status and any
   private-offer dimensions.
4. **Writes verified eligibility to the DynamoDB Global Table** for regional
   admission checks. A Kafka event alone cannot grant or revoke eligibility.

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
for commercial subscription synchronization. Seaplane supplies usage and
per-cluster attribution through Telemeter.

## Lead-region deployment and recovery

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

The environment's lead-region configuration option selects the Regional
Cluster that runs the synchronizer. Its workers share the environment's Kafka
consumer group. The lead role affects eligibility synchronization only.
Every region operates its own RHOBS cell.

If the lead region is unavailable, other regions continue sending both metrics
directly to Telemeter. Eligibility refreshes pause until the synchronizer
recovers. To transfer the lead role, prevent the previous deployment from
writing, change the environment's lead-region setting, and resume consumption
with the same group. Reconcile pending work against RHIT, including refreshes
whose Kafka offsets were already committed.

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

### Infrastructure and billing accounts in the Cluster spec

**`spec.billingAccountId` is optional on create.** If the caller omits it,
the Platform API populates it from `spec.accountId`, the infrastructure AWS
account derived from the authenticated identity. The infrastructure account
owns the cluster and always determines its `account-<infra-account-id>`
namespace. Selecting a payer does not change ownership or access.

The API applies the same checks to defaulted and explicit billing accounts.
It validates the 12-digit ID, verifies the payer's authority and organization
linkage, and checks the local DynamoDB replica for an active HCP purchase.
Initially, the payer must match the infrastructure account. A different payer
requires verified delegation before it can be supported.

For example, if infrastructure account `012345678901` omits the billing
account and passes validation, the Platform API stores these Cluster fields:

```yaml
metadata:
  namespace: account-012345678901
spec:
  accountId: "012345678901"
  billingAccountId: "012345678901"
```

### Regional billing binding

The operator copies the infrastructure owner from `spec.accountId` and the
validated payer from `spec.billingAccountId` into the billing binding. The
exporter uses the payer for `billing_marketplace_account` on `ocm_subscription`.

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
    participant Exporter as Billing Metadata Exporter
    participant MC as MC observability
    participant RHOBS as Regional RHOBS cell
    participant TEL as Telemeter

    Customer->>API: Create Cluster with optional spec.billingAccountId
    API->>API: Derive spec.accountId and namespace from the infrastructure account
    opt spec.billingAccountId omitted
        API->>API: Set spec.billingAccountId to spec.accountId
    end
    break Invalid billing account ID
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
        API->>DB: Store Cluster with validated payer in the infrastructure account namespace
        DB-->>API: Assigned Cluster UID
        API-->>Customer: Cluster creation accepted
        DB-->>Operator: Cluster observed for reconciliation
        Operator->>DB: Ensure ClusterBilling binds Cluster UID and HostedCluster UUID to the snapshot
        DB-->>Operator: Binding persisted
        Operator->>Operator: Allow provisioning after all admission checks pass
        par Correlation while metering
            RHOBS->>Exporter: Collect subscription metrics
            Exporter->>DB: Read effective billing bindings
            DB-->>Exporter: HostedCluster UUID, payer, external org and product
            Exporter-->>RHOBS: ocm_subscription with Seaplane="true"
            RHOBS->>TEL: Push correlation with HostedCluster UUID as _id
        and HyperShift metering
            MC->>RHOBS: Forward HyperShift vCPU samples
            RHOBS->>TEL: Push metering with the same _id
        end
    end
```

The operator retries the binding step using the same Cluster UID and HostedCluster
UUID. Cluster and NodePool provisioning wait until the binding is durable.
Publication runs asynchronously. The two streams can arrive at different
times. Each regional RHOBS cell forwards both directly to Telemeter.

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

## Metering and attribution contract

### Regional RHOBS cell inputs

Each RC's RHOBS cell receives two independent streams. Management cluster
observability supplies the HyperShift vCPU gauge. The Billing Metadata Exporter
on the RC supplies the correlation gauge. Both use `HostedCluster.spec.clusterID`
as `_id`. The regional Cluster UID, infrastructure account, and cluster name
cannot substitute for this UUID.

| Source metric                                | Producer                                      | Value and labels                                                                                                                       |
| -------------------------------------------- | --------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| `hypershift_cluster_vcpus`                   | HyperShift Operator on the management cluster | Gauge: nonnegative worker vCPU count, including valid zero. `-1` means unknown. Source labels: `_id`, `namespace`, `name`, `platform`. |
| `hypershift_cluster_vcpus_computation_error` | HyperShift Operator on the management cluster | Diagnostic gauge: `1` on computation failure, absent otherwise. Same source labels plus `reason`. Exclude from billable usage.         |
| `ocm_subscription`                           | Regional Billing Metadata Exporter            | Gauge: `1` for each binding in `Metering`. Expose throughout the effective interval and stop at closure. Required labels below.        |

The [HyperShift metric definitions](https://github.com/openshift/hypershift/blob/e46e565e354eeeb97acb097998d8642e08d3f298/hypershift-operator/controllers/nodepool/metrics/metrics.go#L88-L104)
and [emission logic](https://github.com/openshift/hypershift/blob/e46e565e354eeeb97acb097998d8642e08d3f298/hypershift-operator/controllers/nodepool/metrics/metrics.go#L584-L610)
define the source gauges. The billing contract does not require a `cluster_type`
label or use it to join the streams.

### How the synchronizer supplies correlation data

The lead-region synchronizer writes verified eligibility to DynamoDB by
AWS payer and HCP product. At admission the regional Platform API reads the
local replica and persists the verified snapshot with the Cluster. The
operator associates that snapshot with the HostedCluster UUID in `ClusterBilling`.
This is where an account-level purchase becomes a cluster-level association.

The exporter reads only the effective regional binding. It needs no Kafka,
RHIT, or DynamoDB access. The synchronizer neither reads vCPU samples nor
publishes metrics. Existing bindings remain available during a synchronization
outage, and later eligibility changes cannot rewrite historical attribution.

| Required `ocm_subscription` label | Value                                                                    |
| --------------------------------- | ------------------------------------------------------------------------ |
| `_id`                             | HostedCluster UUID from the binding, identical to the HyperShift `_id`   |
| `Seaplane`                        | `"true"` (capital `S`)                                                   |
| `external_organization`           | Verified external Red Hat org ID from the binding                        |
| `billing_marketplace_account`     | Validated `spec.billingAccountId` from the binding, as a 12-digit string |
| `product`                         | `"moa-hostedcontrolplane"`                                               |
| `support`                         | Support level recorded in the binding, e.g. `"Premium"`                  |
| `billing_model`                   | `"marketplace"`                                                          |
| `billing_marketplace`             | `"aws"`                                                                  |
| `metered_by_rh`                   | `"true"`                                                                 |

Example source samples for the same HostedCluster:

```text
hypershift_cluster_vcpus{_id="af0f23fe-4277-468c-8a08-d2371b9a829a",namespace="clusters",name="example",platform="AWS"} 8
ocm_subscription{_id="af0f23fe-4277-468c-8a08-d2371b9a829a",Seaplane="true",external_organization="16866940",product="moa-hostedcontrolplane",support="Premium",billing_model="marketplace",billing_marketplace="aws",billing_marketplace_account="012345678901",metered_by_rh="true"} 1
```

### Telemeter and SubWatch inputs

The [HyperShift collector](https://github.com/openshift/hypershift/blob/e46e565e354eeeb97acb097998d8642e08d3f298/hypershift-operator/controllers/nodepool/metrics/metrics.go#L384-L448)
reports cluster-wide vCPUs. The
[Telemeter rules](https://github.com/openshift/telemeter/blob/70d502c8e8cbdb08f8c1215b65e88fa3ede14b16/jsonnet/telemeter/rules.libsonnet#L347-L466)
consume `hostedcluster:hypershift_cluster_vcpus:max`. Forwarding only the raw
`hypershift_cluster_vcpus` gauge does not establish that this intermediate
series exists. Confirm with RHOBS and Telemeter which side produces it and
at what cadence. The following reflects the linked revisions, not a verified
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
reads `billing_marketplace_account` for AWS. A one-time creation event would
fall outside the metadata window, so the exporter must keep reporting the
binding while metering. For the example above, eight vCPUs for a complete
hour yield one control plane unit and two worker units before coverage.

Usage must match the reporting management cluster's assigned UUIDs.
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

These rules provide regional monitoring context. The billing contract leaves
storage, recording-rule placement, and forwarding inside the RHOBS cell to
the observability team.

## Delivery and failure handling

Verify direct delivery from each regional RHOBS cell to Telemeter for both
streams. Confirm the authentication and renewal mechanism with the
observability team. The lead region is never a relay for other regions.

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
| Platform                      | Which regions can take over the lead role within the freshness limit? Who owns the Global Table and where may payer data replicate?                                      |
| Product / Seaplane API        | Which environments support Marketplace billing, delegated payers, and what eligibility freshness and revocation policies apply?                                          |
| Observability / Telemeter     | Where is the intermediate vCPU series produced? Which independent ingress supports renewal, deduplication, and historical delivery?                                      |
| SubWatch / Finance            | Confirm deployed labels and rules, first and final eligible windows, zero workers, private-offer units and scope, and replay deadlines.                                  |

## Future work: shared global cluster

If Seaplane introduces a global Kubernetes cluster for shared services in
each environment's control account, consider moving the Subscription
Synchronizer there. This would let the team upgrade or retire any Regional
Cluster without first transferring the lead role. Weigh that benefit against
the cost of operating the global cluster and maintaining its own recovery plan.

The move would change where reconciliation runs. Regional admission would
still read local DynamoDB replicas, and each RHOBS cell would continue to
push both metric streams directly to Telemeter. To migrate, stop the
lead-region writer, transfer the same Kafka consumer group and outstanding
refresh work to the global cluster, then verify eligibility against RHIT
before resuming writes.
