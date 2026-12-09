# helm-chart-ecr

Private ECR repositories for Helm OCI charts (ROSAENG-76426 Vector pilot).

Bootstrap packages `argocd/config/shared/vector/operand` and pushes
`oci://<account>.dkr.ecr.<region>.amazonaws.com/vector:<chart-version>`.
Argo CD pulls that chart through a Helm OCI repository secret; a CronJob in
the Argo CD wrapper refreshes the 12h ECR token using the Pod Identity
attached here.

This module does not build charts. Konflux / registry.redhat.io publish is
out of scope for the pilot.
