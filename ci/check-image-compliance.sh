#!/usr/bin/env bash
# CI entrypoint for GitOps image compliance (ROSAENG-67996).
# Helm-templates wrapper charts and fails if a rendered image is not a
# compliant registry, first-party ECR, or ci/image-exceptions.yaml prefix.

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
make check-image-compliance
