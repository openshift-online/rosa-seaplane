{{/*
Compute a deterministic content hash of all provisioning ConfigMap content.
Hashes only stable provisioning inputs: datasource configuration, dashboard
provider structure, management-cluster list (which drives per-MC CloudWatch
datasource generation), and the AWS region (used in datasource URLs). The
hash changes when any provisioning content changes, triggering a Grafana
pod rollout.

Dashboard JSON content changes are picked up by Grafana's built-in file
provisioner (updateIntervalSeconds) without a pod restart; they are excluded
from the rollout hash to avoid unnecessary disruption.
*/}}
{{- define "grafana-wrapper.provisioningChecksum" -}}
{{- $input := dict -}}
{{- $_ := set $input "aws_region" (.Values.global.aws_region | default "") -}}
{{- $_ := set $input "management_clusters" (.Values.global.management_clusters | default "") -}}
{{- $_ := set $input "dashboardsConfigMaps" (.Values.dashboardsConfigMaps | default dict | keys | sortAlpha | toYaml) -}}
{{- $_ := set $input "dashboardProviders" (.Values.dashboardProviders | default dict | toYaml) -}}
{{- $input | toYaml | sha256sum -}}
{{- end -}}
