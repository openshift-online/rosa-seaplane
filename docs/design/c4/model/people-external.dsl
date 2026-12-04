# People -----------------------------------------------------------------
group "People" {
    group "Customer" {
        endUser       = person "End User" "ROSA customer creating and managing hosted clusters via AWS IAM credentials."
        customerAdmin = person "Customer Admin" "Administrator of an enrolled customer AWS account; manages the Cedar authorization policies and attachments that grant that account's IAM principals access to the Platform API."
    }
    sre = person "SRE / Operator" "Red Hat SRE running audited, time-boxed operational actions."
}

# External systems -------------------------------------------------------
registries     = softwareSystem "Container Image Registries" "Where the region's images come from: Konflux's quay.io workspace (Seaplane components), registry.redhat.io (Red Hat products), public.ecr.aws, and Amazon ECR in a shared account (e.g. kube-applier and the pipeline tooling image). Referenced mostly by digest, some by tag only." "External"
configRepo     = softwareSystem "Config Git Repo" "openshift-online/rosa-seaplane: version-controlled source of truth for image references, Helm charts, and Terraform modules (current environments track its main branch) — the region is changed by redeploying from here (GitOps) rather than mutating live state directly, wherever reasonable." "External"
slack          = softwareSystem "Slack" "Receives CodeBuild pipeline FAILED notifications." "External"
pagerDuty      = softwareSystem "PagerDuty" "Incident paging. Alertmanager always routes warning and critical alerts to the PagerDuty receiver. The receiver uses the placeholder integration key 'disabled' when the feature flag is off, as configured for every environment in this repo." "External"
snsSubscribers = softwareSystem "SNS Alert Subscribers" "Team-owned downstream consumers of the regional alerts SNS topic, e.g. automated (AI) remediation. The topic is live and receives every alert; no subscriptions are defined in code yet." "External,Planned"
customerIam    = softwareSystem "Customer AWS IAM / STS" "Customer-owned AWS account; source of SigV4 credentials and sts:GetCallerIdentity for hosted-cluster auth." "External"
rhSso          = softwareSystem "Red Hat SSO" "Red Hat identity provider, intended to issue the Red Hat tokens validated when a customer AWS account is linked. Not built: no Red Hat token handling exists in code; customer accounts are enrolled by a caller from the platform's own account." "External,Planned"
globalState    = softwareSystem "ROSA Global State" "Intended cross-region source of truth for account-to-org links, principal links, and global ROSA policies and attachments (DynamoDB Global Tables). Not built: each region keeps its authorization state in its own RC tables, unreplicated." "External,Planned"
route53Public  = softwareSystem "Route 53 public DNS / Cloudflare" "Parent public DNS zones (openshiftapps.com on Cloudflare in the production design; per-environment Route 53 zones today) delegating to the regional Route 53 zone." "External"
prow           = softwareSystem "Prow (OpenShift CI)" "Runs lint, validation and unit suites on every PR (e2e on demand) and nightly e2e suites against ephemeral, integration and stage; a required merge gate on the Config Git Repo alongside Konflux." "External"
konflux        = softwareSystem "Konflux" "Builds Seaplane component container images and pushes them to its quay.io workspace." "External"
telemeter      = softwareSystem "Telemeter" "Red Hat's centralized fleet-telemetry platform; receives aggregated cluster metrics shipped from the region." "External"
central        = softwareSystem "Central Account" "Per-environment control account shared by every region: runs the CodePipeline/CodeBuild provisioning pipelines, hosts the environment's DNS zone, and holds ZOA's SSM deployment registry (each region's Access endpoint and invoker role, published by that region's RC)." "External"
