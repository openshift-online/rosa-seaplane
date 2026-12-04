# State lives in the MC account bucket under hypershift-conformance/<run-id>.tfstate;
# scripts/hypershift-conformance/mc.sh supplies the backend config at init.
terraform {
  backend "s3" {}
}
