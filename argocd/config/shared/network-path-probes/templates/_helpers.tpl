{{- define "network-path-probes.target" -}}
{{- printf "%s.%s.svc.cluster.local:%d" .destination.service .destination.namespace (int .destination.port) -}}
{{- end -}}

{{- define "network-path-probes.exporter-config" -}}
modules:
  tcp_connect:
    prober: tcp
    timeout: 5s
    tcp:
      preferred_ip_protocol: ip4
{{- end -}}

{{- define "network-path-probes.proxy-config" -}}
defaults
  mode http
  timeout connect 2s
  timeout client 12s
  timeout server 12s
  timeout http-request 5s

frontend prometheus
  bind :9116
  http-request deny unless { method GET } { path -m str /probe }
  http-request set-var(txn.target) url_param(target),url_dec
  http-request deny unless { var(txn.target) -m str {{ . | uniq | sortAlpha | join " " }} }
  http-request set-query target=%[var(txn.target)]&module=tcp_connect
  default_backend exporter

backend exporter
  server exporter 127.0.0.1:9115
{{- end -}}
