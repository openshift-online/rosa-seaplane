{{/*
Compute a deterministic content hash of all provisioning ConfigMap content.
Hashes only stable provisioning inputs: datasource configuration, dashboard
provider structure, and management-cluster list (which drives per-MC
CloudWatch datasource generation). The hash changes when any provisioning
content changes, triggering a Grafana pod rollout.

Dashboard JSON content changes are picked up by Grafana's built-in file
provisioner (updateIntervalSeconds) without a pod restart; they are excluded
from the rollout hash to avoid unnecessary disruption.
*/}}
{{- define "grafana-wrapper.provisioningChecksum" -}}
{{- $input := dict -}}
{{- $_ := set $input "datasources" (.Values.datasources | default dict | keys | sortAlpha | toYaml) -}}
{{- $_ := set $input "dashboardsConfigMaps" (.Values.dashboardsConfigMaps | default dict | keys | sortAlpha | toYaml) -}}
{{- $_ := set $input "management_clusters" (.Values.global.management_clusters | default "") -}}
{{- $_ := set $input "dashboardProviders" (.Values.dashboardProviders | default dict | toYaml) -}}
{{- $input | toYaml | sha256sum -}}
{{- end -}}
