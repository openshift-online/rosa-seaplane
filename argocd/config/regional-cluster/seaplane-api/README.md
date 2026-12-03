# seaplane-api chart

The root ApplicationSet creates an Argo CD Application for this chart
directory. This chart renders the pinned `platform-api` dependency under the
`seaplane-api` alias from
[`rosa-seaplane-api`](https://github.com/openshift-online/rosa-seaplane-api)
directly; it does not create a child Application.

Component values are nested under `seaplane-api`; shared Helm
`global` values are inherited by the dependency. The dependency revision and
vendored archive checksum are recorded in `Chart.sources.yaml` and
`Chart.sources.sha256`.

Before upgrading an existing regional cluster from the child-Application
deployment, follow the [ownership migration procedure](../../../../docs/regional-chart-ownership-migration.md).
