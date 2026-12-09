Vector Helm chart 0.52.0, unpacked from https://helm.vector.dev.

ECS bootstrap packages this directory and `helm push`es it as OCI to the
account ECR repository `vector`. Clusters do not pull from helm.vector.dev.
Bump the operand Chart.yaml version together with `operand.version` on the
wrapper when replacing this tree.
