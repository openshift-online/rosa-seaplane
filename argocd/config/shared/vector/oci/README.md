# Vector Helm OCI input

`vector-0.52.0.tgz` is the `helm.vector.dev` chart, kept in git so
private-cluster bootstrap can `helm push` it to the account ECR without
calling `helm.vector.dev`.

Argo CD does not inflate this tarball. The wrapper renders a child
Application that pulls
`oci://<account>.dkr.ecr.<region>.amazonaws.com/vector:0.52.0`.
