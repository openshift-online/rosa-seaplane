{{/*
Static datasource provisioning content. Used by both the
datasource-provisioning ConfigMap and the provisioning checksum so that
any change to a URL, option, or structure is reflected in the hash.
*/}}
{{- define "grafana-wrapper.staticDatasources" -}}
apiVersion: 1
datasources:
  - name: Thanos
    type: prometheus
    url: http://thanos-query-frontend-thanos-query.thanos:9090
    isDefault: true
    access: proxy
    editable: false
    jsonData:
      timeInterval: "30s"
      httpMethod: POST
  - name: RC Prometheus
    type: prometheus
    url: http://monitoring-prometheus.monitoring:9090
    isDefault: false
    access: proxy
    editable: false
    jsonData:
      timeInterval: "30s"
      httpMethod: POST
  - name: Loki
    type: loki
    url: http://loki-query-frontend.loki.svc:3100
    access: proxy
    editable: false
    jsonData:
      maxLines: 1000
  - name: CloudWatch Logs (Regional)
    type: cloudwatch
    access: proxy
    editable: false
    jsonData:
      authType: default
      defaultRegion: {{ .Values.global.aws_region | default "$AWS_DEFAULT_REGION" }}
      logsTimeout: "15m"
{{- end -}}

{{/*
Per-MC CloudWatch datasource provisioning content. Generated from
global.management_clusters (comma-separated "name:account_id" pairs).
*/}}
{{- define "grafana-wrapper.mcDatasources" -}}
apiVersion: 1
datasources:
{{- $raw := .Values.global.management_clusters | default "" }}
{{- if $raw }}
{{- range $entry := splitList "," $raw }}
{{- $parts := splitList ":" $entry }}
{{- if ge (len $parts) 2 }}
  - name: "CloudWatch Logs ({{ index $parts 0 }})"
    type: cloudwatch
    access: proxy
    editable: false
    jsonData:
      authType: default
      defaultRegion: {{ $.Values.global.aws_region }}
      assumeRoleArn: "arn:aws:iam::{{ index $parts 1 }}:role/{{ index $parts 0 }}-grafana-cw-logs-reader"
      logsTimeout: "15m"
{{- end }}
{{- end }}
{{- else }}
  []
{{- end }}
{{- end -}}

{{/*
Compute a deterministic content hash of all provisioning ConfigMap content.
Hashes the full rendered datasource content (static + MC inputs), dashboard
provider structure, and dashboardsConfigMaps mapping. The hash changes when
any provisioning configuration changes, triggering a Grafana pod rollout.

Dashboard JSON content changes are picked up by Grafana's built-in file
provisioner (updateIntervalSeconds) without a pod restart; they are excluded
from the rollout hash to avoid unnecessary disruption.
*/}}
{{- define "grafana-wrapper.provisioningChecksum" -}}
{{- $input := dict -}}
{{- $_ := set $input "staticDatasources" (include "grafana-wrapper.staticDatasources" .) -}}
{{- $_ := set $input "mcDatasources" (include "grafana-wrapper.mcDatasources" .) -}}
{{- $_ := set $input "dashboardsConfigMaps" (.Values.dashboardsConfigMaps | default dict | keys | sortAlpha | toYaml) -}}
{{- $_ := set $input "dashboardProviders" (.Values.dashboardProviders | default dict | toYaml) -}}
{{- $input | toYaml | sha256sum -}}
{{- end -}}
