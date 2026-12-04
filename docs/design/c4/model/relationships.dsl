# System Context relationships. Container- and component-level relationships
# move into this file as the model grows past a single software system.

# Explicit, tagged container-level RC<->MC arrows, declared first so
# !impliedRelationships's default strategy doesn't create untagged implied
# duplicates from the cross-container component relationships below (which
# would otherwise leak into views that exclude by tag, e.g. the ZOA arrows
# showing up in the regular-user-flow Containers view).
seaplane.mc -> seaplane.rc "Polls desired cluster and add-on configuration from, and reports status back to" "via kube-applier's shared DynamoDB tables" "Desire"
seaplane.rc -> seaplane.mc "Launches (cross-account) and vends scoped ECS Exec credentials for the ZOA Boundary in" "ecs:RunTask via STS AssumeRole" "ZOA"
seaplane.mc -> seaplane.rc "Records ZOA executions, audit, and session reconciliation in" "cross-account, assumed role in the RC account" "ZOA"

customerAdmin -> seaplane.rc.platformApi "Manages authorization policies and attachments via" "HTTPS / AWS SigV4"
customerAdmin -> rhSso "Obtains Red Hat token from" "" "Planned"
endUser -> seaplane.rc.platformApi "Creates and manages hosted clusters via" "HTTPS / AWS SigV4"
sre -> central "Looks up the regional Access endpoint for a deployment via" "SSM (pre-flight discovery, before any regional call)"
seaplane.rc -> central "Publishes its Access endpoint and invoker role for discovery via" "Terraform-managed SSM parameter"
sre -> seaplane.rc.zoaAccessLambda "Starts, lists, joins, and terminates audited boundary sessions via" "HTTPS / AWS SigV4 (Function URL, IAM auth)"
sre -> seaplane.rc.zoaBoundary "Connects to the audited interactive shell via" "ECS Exec / SSM Session Manager"
sre -> seaplane.mc.zoaBoundary "Connects to the audited interactive shell via" "ECS Exec / SSM Session Manager"
seaplane.rc.zoaAccessLambda -> seaplane.mc.zoaBoundary "Launches (cross-account) and vends scoped ECS Exec credentials for" "ecs:RunTask via STS AssumeRole"
seaplane.mc.zoaApiLambda -> seaplane.rc.zoaDataStore "Records execution and audit entries in, uploads Trusted Action output/logs to" "cross-account, assumed role in the RC account"
seaplane.mc.zoaWorkerLambda -> seaplane.rc.zoaDataStore "Reconciles async executions, runs garbage collection, and reaps idle/expired boundary sessions in" "cross-account, assumed role in the RC account"

seaplane.rc.argoCdRc -> registries "Deploys platform and component images from"
seaplane.mc.argoCdMc -> registries "Deploys platform and component images from"
seaplane.rc.argoCdRc -> configRepo "Reads Helm charts and image references from"
seaplane.rc -> configRepo "Reads Terraform modules from" "Applied by the Central account's provisioning pipeline, not an RC-internal component"
seaplane.mc.argoCdMc -> configRepo "Reads Helm charts and image references from"
seaplane.mc -> configRepo "Reads Terraform modules from" "Applied by the Central account's provisioning pipeline, not an MC-internal component"
central -> seaplane "Applies Terraform to the RC and MC accounts and bootstraps ArgoCD, triggered by pushes to the Config Git Repo's tracked branch" "CodePipeline/CodeBuild via an assumed account-admin role; ArgoCD bootstrap via an ECS task with an EKS cluster-admin access entry"
seaplane.rc.platformApi -> rhSso "Validates Red Hat token during account bootstrap" "" "Planned"
seaplane.rc.platformApi -> globalState "Reads and writes global identity, policy and attachment state in" "" "Planned"
central -> slack "Sends RC/MC provisioning-pipeline failure notifications to" "EventBridge + Lambda (feature-flagged)"
seaplane.rc.alertmanager -> pagerDuty "Routes warning and critical alerts to" "PagerDuty integration key (placeholder in every checked-in environment)"
seaplane.rc.alertmanager -> snsSubscribers "Publishes every regional alert to" "regional SNS topic (live; no subscriptions defined in code)"
customerIam -> seaplane.rc.platformApi "Issues SigV4 credentials used to authenticate requests to"
route53Public -> seaplane.rc "Delegates regional DNS zones to"
seaplane.rc -> telemeter "Forwards fleet-wide metrics to"

seaplane.mc.kubeApplier -> seaplane.rc.desireTables "Polls desired cluster and add-on configuration from, and reports status back to"
seaplane.mc.hyperShiftOperator -> seaplane.customerHostedCluster "Creates and manages the lifecycle of the hosted control plane for"
seaplane.customerHostedCluster -> seaplane.mc "Worker nodes (in the customer's own AWS account) connect to the hosted control plane's API in"

konflux -> registries "Builds and pushes Seaplane component images to" "quay.io"
prow -> configRepo "Gates merges — blocks bad changes before they reach the deployment pipeline"
prow -> seaplane "Runs e2e and upgrade test suites against — validates which OCP Z/Y releases are safe for the fleet to adopt, protecting the platform from bad payloads and underpinning reliability"
