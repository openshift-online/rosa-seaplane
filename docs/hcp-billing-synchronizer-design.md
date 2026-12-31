# HCP billing: Subscription Synchronizer design

**Status:** Proposed · [ROSA HCP billing architecture](hcp-billing.md)

The synchronizer answers one question for regional admission: **Which Red Hat
organization has an eligible HCP purchase for this AWS payer and product, and
for what period?**

Use Kafka to discover changes and RHIT REST APIs to verify current state.
The Entitlement Gateway documents a lookup by AWS account ID without a known
Red Hat organization. Use that lookup when the payer is known first.

## Potential simplification: one eligibility API

If the Entitlement Gateway supplies the payer, organization, HCP product,
subscription status, and effective dates for every purchase, the synchronizer
could use it as its **only REST API for eligibility**. This would remove the
Subscription Search client and the logic for matching records and resolving
discrepancies between two APIs.

First verify that the Gateway can also discover purchases that predate Kafka
retention and detect transfers, cancellations, and expired entitlements. If
it supports individual lookups but cannot list all HCP purchases, keep
Subscription Search for initial inventory and periodic reconciliation.
The [validation gates](#evidence-and-validation-gates) cover both cases.

## Deployment and data flow

An environment configuration option selects one lead Regional Cluster to run
the synchronizer. Its workers share one Kafka consumer group per environment.
The lead region writes verified eligibility to a DynamoDB Global Table.
Every region, including the lead, reads its local replica.

```mermaid
flowchart LR
    subgraph RHIT["Red Hat IT"]
        SubEvents[Subscription events]
        PartnerEvents[Partner entitlement events]
        Search[Subscription Search v5]
        Gateway[Entitlement Gateway v1]
    end
    subgraph Lead["Configured lead region"]
        SubEvents --> Refresh[Schedule refresh]
        PartnerEvents --> Refresh
        Schedule[Baseline and periodic reconciliation] --> Refresh
        Refresh --> Sync[Subscription Synchronizer]
    end
    Sync <-->|Org or subscription number| Search
    Sync <-->|AWS payer or RH org| Gateway
    Sync -->|Verified eligibility| Table[DynamoDB Global Table]
    subgraph Regional["Every region"]
        Table --> Replica[Local replica]
        Replica --> API[Platform API]
        API -->|Validated snapshot| DB[Regional seaplane-db]
        DB -->|Effective cluster binding| Exporter[Billing Metadata Exporter]
        Exporter --> Cell[Regional RHOBS cell]
        HyperShift[HyperShift usage via MC observability] --> Cell
    end
    Cell -->|Correlation and metering| Telemeter
```

The lead region has no role in forwarding another region's metrics. Regional
admission can continue during a synchronizer rollout or RHIT outage while the
local evidence is valid and fresh. Existing billing bindings remain available
independently of eligibility refreshes.

## Kafka inputs

The two feeds describe different parts of a purchase. Confirm the exact topic
names, access, retention, and coverage for each environment with RHIT.

| Feed                      | Documented topic or candidate                                                                                                                                                                                                                                                                                                                                                        | What it supplies                                                                                                                                 |
| ------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| Subscription Service v1.0 | `platform.rhit.subscription.canonical` is a candidate. [SubWatch configuration](https://github.com/RedHatInsights/rhsm-subscriptions/blob/3622f76bfbd19998f0972723112b6bc512f21a8f/swatch-contracts/src/main/resources/application.properties#L196-L204) uses `subscription.subscriptions.private`. Confirm the supported feed rather than assuming these names are interchangeable. | RH org, subscription number, parent SKU, child product statuses, quantity, and effective dates. No AWS payer or Marketplace contract dimensions. |
| Entitlement Gateway       | `partner-integration.entitlement-gateway.partner-entitlement.protected`, documented under `GET /v1/kafka/example/partner-message` in the [Gateway OpenAPI](https://entitlement-gateway.api.redhat.com/api-docs).                                                                                                                                                                     | AWS account and product identifiers, linkage and transfer information, or contract changes depending on `action`.                                |

### Event handling

| Event                                   | Refresh behavior                                                                                                                                                                                 |
| --------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Subscription `CREATE`, `UPDATE`, `SYNC` | Use `payload.customerId` as the external RH org and `payload.product.sku` as the parent SKU. Retain `payload.subscriptionNumber` for correlation. Refresh all applicable purchases for that org. |
| `entitlement-linked`                    | Refresh `redHatAccountId` and the AWS payer/product in `cloudIdentifiers`. Verify the association through REST before publishing it.                                                             |
| `entitlement-transferred`               | Refresh both `sourceRhAccountId` and `destinationRhAccountId` for the affected payer. Resolve conflicts before accepting a new binding.                                                          |
| `contract-updated`                      | Refresh the payer and product. `currentDimensions[]` can be empty when a private offer ends. That alone does not establish that the Marketplace subscription ended.                              |
| `redhat-subscription-created`           | Resolve `redHatSubscriptionNumber` through Search when present. Use the AWS payer/product for a Gateway lookup when the org is absent.                                                           |

Illustrative subset of the Gateway's `entitlement-linked` example:

```json
{
  "action": "entitlement-linked",
  "redHatAccountId": "12345678",
  "redHatSubscriptionNumber": "10000001",
  "cloudIdentifiers": {
    "partner": "aws_marketplace",
    "awsCustomerAccountId": "012345678901",
    "productCode": "<aws-product-code>"
  }
}
```

The Gateway documents `cloudIdentifiers.awsCustomerAccountId` as nullable
before linking. `redHatSubscriptionNumber` can also be null before subscription
creation. Retry incomplete associations using the available identifiers. The
subscription event's `expireAt` is message expiry, not the purchase end date.
Neither reviewed feed guarantees a dedicated unlink or cancellation event.

## REST lookups and responses

The examples below are illustrative projections with synthetic identifiers.
They show the field names to preserve in client models and contract tests.

### Entitlement Gateway: start with an AWS payer

The [production](https://entitlement-gateway.api.redhat.com/api-docs) and
[stage](https://ibm-entitlement-gateway.stage.api.redhat.com/api-docs) OpenAPI
documents describe `POST /v1/partnerSubscriptions` and
`POST /v1/partnerEntitlements` with the same query and page models. Use
`/v1/partnerSubscriptions` for the initial integration. The provider's
`queryAwsByPartnerId` example omits `rhAccountId`:

```json
{
  "sourcePartner": "aws",
  "customerAwsAccountId": "012345678901",
  "page": { "number": 0, "size": 20 }
}
```

For an org-first lookup use `rhAccountId`. The schema also documents `sku`,
`skuList`, `vendorProductCode`, and `awsLicenseArn`. Verify the supported HCP
filter combinations before relying on them for an inventory scan.

```json
{
  "content": [
    {
      "id": "<gateway-record-id>",
      "rhAccountId": "12345678",
      "sourcePartner": "aws_marketplace",
      "partnerIdentities": {
        "customerAwsAccountId": "012345678901",
        "awsCustomerId": "<opaque-customer-id>",
        "sellerAccountId": "123456789012",
        "licenseArn": "<optional-concurrent-agreement-license-arn>"
      },
      "rhEntitlements": [
        { "sku": "<hcp-sku>", "subscriptionNumber": "10000001" }
      ],
      "purchase": {
        "vendorProductCode": "<aws-product-code>",
        "contracts": []
      },
      "status": "SUBSCRIBED",
      "entitlementDates": {
        "startDate": "2026-01-01T00:00:00Z",
        "endDate": "2027-01-01T00:00:00Z"
      }
    }
  ],
  "page": { "number": 0, "size": 20, "totalPages": 1, "totalElements": 1 }
}
```

- The request uses `sourcePartner: "aws"`; the AWS response example uses
  `"aws_marketplace"`. The payer field also changes spelling between Gateway
  Kafka (`awsCustomerAccountId`) and REST (`customerAwsAccountId`).
- Read every page using zero-based `page.number` and `page.totalPages`.
  Evaluate all matching entries and all `rhEntitlements[]`, including
  concurrent agreements. A complete page is not necessarily a complete result.
- The provider's `PageV1.content.items` is unconstrained. The AWS example
  and [typed client schema](https://github.com/RedHatInsights/rhsm-subscriptions/blob/3622f76bfbd19998f0972723112b6bc512f21a8f/clients/rh-partner-gateway-client/rh-partner-gateway-api-spec.yaml)
  document expected fields but do not guarantee their presence for every HCP offer.

### Subscription Search v5: start with an org or subscription number

The [Subscription Search client OpenAPI](https://github.com/RedHatInsights/rhsm-subscriptions/blob/3622f76bfbd19998f0972723112b6bc512f21a8f/clients/subscription-client/subscription-api-spec.yaml)
documents searches by `web_customer_id` or `subscription_number`. Request
external references explicitly. Example organization request:

```http
GET /svcrest/subscription/v5/search/criteria;web_customer_id=12345678/options;products=ALL;showExternalReferences=true;firstResultIndex=0;maxResults=100/
```

HTTP 200 returns an array:

```json
[
  {
    "id": 42,
    "subscriptionNumber": "10000001",
    "webCustomerId": 12345678,
    "quantity": 1,
    "effectiveStartDate": 1767225600000,
    "effectiveEndDate": 1798761600000,
    "subscriptionProducts": [{ "sku": "<hcp-sku>" }],
    "externalReferences": {
      "awsMarketplace": {
        "customerAccountID": "012345678901",
        "productCode": "<aws-product-code>"
      }
    }
  }
]
```

Page by `firstResultIndex` and `maxResults`. Search dates are epoch
milliseconds; Gateway dates are date-time strings. The partial client schema
marks dates and `externalReferences` optional. Confirm how inactive products,
missing references, and end-of-pagination are represented by the provider.

## Field ownership and DynamoDB contract

Use one decision per AWS payer and product in the environment's Global Table.
The proposed key is `PK = AWS#<payer-account-id>`, `SK = PRODUCT#<aws-product-code>`.

| Field                               | Source and reconciliation                                                                                                                                                                                                              |
| ----------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| AWS payer                           | Match Search `externalReferences.awsMarketplace.customerAccountID` to Gateway `partnerIdentities.customerAwsAccountId`. Preserve 12 digits, including leading zeros. Never use an opaque customer ID or seller ID as the payer.        |
| `externalOrgId`                     | Match Gateway `rhAccountId` to Search `webCustomerId` and subscription event `payload.customerId`. Normalize to a string.                                                                                                              |
| Product code and SKU                | Match Search `awsMarketplace.productCode` to Gateway `purchase.vendorProductCode`. Validate the parent SKU and `rhEntitlements[].sku` against the approved HCP catalog. `MW02393` is a historical example, not a production allowlist. |
| `purchaseRefs`                      | Match Search `subscriptionNumber` to Gateway `rhEntitlements[].subscriptionNumber`. Preserve applicable Gateway record IDs and `partnerIdentities.licenseArn` when present. Keep distinct agreements separate.                         |
| `status`, `validFrom`, `validUntil` | Derive from verified purchase status and effective periods across matching purchases. Use the currently covered interval; never bridge a gap between agreements. Confirm status precedence and end-date semantics with RHIT.           |
| `revision`, `verifiedAt`            | Generated by the synchronizer after a complete successful refresh. An event timestamp is not a verification timestamp.                                                                                                                 |
| Private offer dimensions            | Gateway `purchase.contracts[].dimensions[]` uses `name` and string `value`; Kafka `currentDimensions[]` uses `dimensionName`, `dimensionValue`, and `expirationDate`. SubWatch owns coverage and deductions.                           |

### Regional handoff

The Platform API resolves `spec.billingAccountId` from the request or defaults
it to `spec.accountId`. It applies identical eligibility checks in both cases.
The authenticated infrastructure account continues to determine ownership and
the `account-<infra-account-id>` namespace. A purchase association alone does
not grant cross-account billing authority.

The regional binding records the verified payer, external organization,
support, eligibility revision, and HostedCluster UUID. The exporter maps these
to `billing_marketplace_account`, `external_organization`, `support`, and `_id`.
The HCP product policy supplies the support level; confirm its source with
Product. The exporter sets `Seaplane="true"`, `product="moa-hostedcontrolplane"`,
`billing_model="marketplace"`, `billing_marketplace="aws"`, and
`metered_by_rh="true"` on `ocm_subscription`. HyperShift reports vCPUs
independently. See the [metric contract](hcp-billing.md#metering-and-attribution-contract).

## Reconciliation and recovery

1. Capture incoming changes while importing a baseline of existing purchases.
   Replay pending refreshes after the baseline so concurrent changes survive.
2. Durably schedule work before committing Kafka offsets. Coalesce repeated
   changes by org or payer/product. A delayed event triggers a current-state
   read rather than restoring an older association.
3. Complete all required REST reads before publishing. Reconcile previously
   known keys as well as current results. Preserve the last verified record
   and timestamp on incomplete reads. Surface conflicting orgs as ambiguous
   and block new admission until resolved.
4. Use conditional revisions to reject stale writes. Revoke only on confirmed
   loss of the last eligible purchase. A private offer ending or an empty list
   of dimensions does not by itself revoke the underlying subscription.
5. Periodically refresh known records and rediscover purchases missed by Kafka.
   Track consumer lag, refresh failures, verification age, and replica delay.
   When transferring the lead role, prevent the old writer from publishing
   before enabling its replacement. Resume the same consumer group and recover
   outstanding work.

## Evidence and validation gates

The [subscription event model](https://github.com/RedHatInsights/rhsm-subscriptions/blob/3622f76bfbd19998f0972723112b6bc512f21a8f/swatch-contracts/src/main/resources/META-INF/openapi.yaml#L1288-L1360)
distinguishes the parent SKU from child product statuses. Test with different
parent and child SKUs to verify that filtering uses `payload.product.sku`.
The Gateway provider schema documents `sourcePartner`, `sku`, `skuList`,
and `awsLicenseArn` filters missing from the SubWatch client spec, which
lists `source`. Validate the filters against the provider's API.

Before relying on the Gateway as the sole eligibility source:

- [ ] Obtain the provider's full Subscription Search OpenAPI and sanitized HCP
      responses from both services. Confirm product mappings, status semantics,
      support level, and permitted query scope.
- [ ] Compare payer-first and org-first results for pay-as-you-go, private
      offers, concurrent agreements, pending links, transfers, cancellation,
      and multiple pages. Verify that `SUBSCRIBED` plus the effective interval
      and product match establishes provisioning eligibility.
- [ ] Confirm which Kafka topics Seaplane may consume and whether they cover
      unlinking, cancellation, and expiration. Demonstrate recovery after a
      missed event and an out-of-order transfer.
- [ ] Verify that a product-scoped Gateway query can discover the full HCP
      inventory without a known org or payer, including purchases predating
      Kafka retention. Otherwise retain a separate inventory source.
