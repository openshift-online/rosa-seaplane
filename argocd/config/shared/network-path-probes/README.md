# Network path probes

This shared chart runs a TCP probe from a dedicated pod in each declared source namespace. Prometheus probes only the paths in the reviewed matrix. The chart is disabled by default and includes no live paths.

## Enablement

Review the source namespaces and existing ClusterIP services with the platform owners. Set the image digest, path matrix, and enablement in `applications.<cluster-type>.network-path-probes` in the environment configuration. Regenerate the deployment files with `uv run scripts/render.py`. The [synthetic test values](../../../../ci/fixtures/network-path-probes-values.yaml) show the expected shape.

Before enabling a matrix:

- Confirm NetworkPolicy enforcement on the source namespaces. The prober's service accepts connections only from Prometheus pods in `monitoring` when the policy is enforced.
- Use only exact, in-cluster services backed by the declared pod labels. Check that the selected pods and their target port match the service endpoints. ExternalName and headless services are outside the intended scope.
- For each denied path, identify a contemporaneous allowed control from a different namespace to the identical service and port. Use these paths for destination-side isolation claims. The prober's own egress allowlist permits each tested destination, so this check cannot establish application-side egress restrictions.
- Mirror a reviewed release of `quay.io/prometheus/blackbox-exporter` into the existing shared ECR component registry and set its digest. Mirroring a prebuilt image requires no new Konflux build. If the platform requires a first-party artifact, build it in Konflux and supply that digest. The target filter runs the existing digest-pinned Red Hat Hummingbird HAProxy image.

The blackbox exporter binds to loopback. HAProxy permits only the known service and port combinations on `GET /probe` and constructs the entire exporter query with a fixed TCP module. Egress is restricted to cluster DNS and the declared destinations. The prober uses no Kubernetes API credentials.

## Metrics

Each `Probe` scrapes once a minute with a ten-second timeout. The `probe_success` sample carries `path`, `destination` (the exact service and port), `expected` (`allow` or `deny`) and `source_namespace`, and the denied path includes `control_path`. Prometheus supplies the existing `cluster` label. A denied probe needs a successful allowed control for the same destination in the same interval. A missing probe or failed scrape is missing evidence.

A successful TCP probe confirms a connection to the Service from the dedicated probe pod. Platform application identities and hosted control plane slot boundaries require separate evidence.
