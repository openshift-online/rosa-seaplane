{{/*
HyperShift operator image. global.hypershift_operator_image (from the ArgoCD
cluster-secret annotation hypershift_operator_image) overrides the chart value
when non-empty; otherwise hypershift.hypershift.image is used.
*/}}
{{- define "hypershift.operatorImage" -}}
{{- $img := .Values.hypershift.hypershift.image -}}
{{- with .Values.global -}}
{{- with .hypershift_operator_image -}}
{{- $img = . -}}
{{- end -}}
{{- end -}}
{{- $img -}}
{{- end -}}
