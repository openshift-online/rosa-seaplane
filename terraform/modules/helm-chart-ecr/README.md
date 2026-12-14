# helm-chart-ecr

Private ECR repositories for Helm OCI charts (ROSAENG-76426 Vector pilot).

Bootstrap `helm push`es `argocd/config/shared/vector/oci/vector-0.52.0.tgz` to
`oci://<account>.dkr.ecr.<region>.amazonaws.com/vector:<chart-version>`.
Argo CD pulls that chart through a Helm OCI repository secret; a CronJob in
the Argo CD wrapper refreshes the 12h ECR token using the Pod Identity
attached here.

This module does not build charts. The tarball in git is bootstrap input
only; GitOps does not inflate it.
