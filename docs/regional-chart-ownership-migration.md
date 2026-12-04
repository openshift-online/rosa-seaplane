# Regional chart ownership migration

This procedure applies when upgrading an existing Regional Cluster from the
child-Application deployment of `seaplane-api` and `seaplane-operator` to the
direct vendored-chart deployment. Fresh clusters do not need this handoff.

Previously, the ApplicationSet created root Applications named `platform-api`
and `hyperfleet` from their chart directory names. Those charts created child
Applications named `seaplane-api` and `seaplane-operator`, each with
`resources-finalizer.argocd.argoproj.io`. The ApplicationSet now creates the
direct-chart Applications using the component names `seaplane-api` and
`seaplane-operator`. These names overlap the old child Applications during
upgrade. Argo CD may update or recreate those Application objects; their
finalizers may cascade-delete chart-managed workloads, which the direct charts
then recreate. A brief API and operator outage is acceptable. Do not manually
remove finalizers.

## Upgrade and verify

Run this on an existing non-production Regional Cluster before production use.
Verify that the new component-named root Applications converge on the direct
charts and recreate the workloads after the old root/child Application
transition.

1. Before the upgrade, record the old root and child Application status and
   confirm both workloads are healthy:

   ```bash
   kubectl -n argocd get applications platform-api hyperfleet seaplane-api seaplane-operator
   kubectl -n platform-api rollout status deployment/platform-api
   kubectl -n seaplane rollout status statefulset/seaplane-operator
   ```

2. Apply the revision that renders the vendored charts directly and allow Argo CD
   to sync. Expect temporary unavailability while chart-managed resources are
   deleted and recreated.

3. Confirm `seaplane-api` and `seaplane-operator` are Synced and Healthy, the old
   root Applications `platform-api` and `hyperfleet` are gone, and both rollout
   checks from step 1 succeed again. Verify the new Applications render the
   direct chart paths and report the API and operator workloads among their
   managed resources.

If either workload does not return to Ready or the new Applications do not
converge on the direct charts, stop the rollout and restore service before
proceeding. Successful deletion alone is not proof of a completed migration;
verify the Applications are Healthy and the workloads return to Ready.
