#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACKAGE_DIR="${1:-${SCRIPT_DIR}/package}"
EXPECTED_SUFFIX="/sso_authorizer/package"

case "${PACKAGE_DIR}" in
  *"${EXPECTED_SUFFIX}") ;;
  *) echo "Refusing to build into unexpected package directory: ${PACKAGE_DIR}" >&2; exit 2 ;;
esac

PACKAGE_PARENT="$(dirname "${PACKAGE_DIR}")"
mkdir -p "${PACKAGE_PARENT}"
# Hash stable relative names, not the per-run CodeBuild checkout path. Include
# the build script so packaging changes also invalidate an existing cache.
REQUIREMENTS_HASH="$(cd "${SCRIPT_DIR}" && sha256sum requirements.txt authorizer.py package.sh | sha256sum | cut -d ' ' -f 1)"
if [[ -f "${PACKAGE_DIR}/.requirements.sha256" ]] && [[ "$(cat "${PACKAGE_DIR}/.requirements.sha256")" == "${REQUIREMENTS_HASH}" ]]; then
  exit 0
fi

BUILD_DIR="$(mktemp -d "${PACKAGE_PARENT}/.package-build.XXXXXX")"
trap 'rm -rf "${BUILD_DIR}"' EXIT

python3 -m pip install \
  --quiet \
  --disable-pip-version-check \
  --no-compile \
  --only-binary=:all: \
  --platform manylinux2014_x86_64 \
  --python-version 3.12 \
  --implementation cp \
  --abi cp312 \
  --target "${BUILD_DIR}" \
  -r "${SCRIPT_DIR}/requirements.txt" >&2
cp "${SCRIPT_DIR}/authorizer.py" "${BUILD_DIR}/authorizer.py"
printf '%s\n' "${REQUIREMENTS_HASH}" > "${BUILD_DIR}/.requirements.sha256"
# ZIP metadata must not depend on checkout/install times or the runner's umask.
# Lambda needs readable files and traversable directories, not executable files.
find "${BUILD_DIR}" -type f -exec chmod 0644 {} +
find "${BUILD_DIR}" -type d -exec chmod 0755 {} +
TZ=UTC find "${BUILD_DIR}" -exec touch -t 198001010000.00 {} +
rm -rf "${PACKAGE_DIR}"
mv "${BUILD_DIR}" "${PACKAGE_DIR}"
trap - EXIT
echo "Built Lambda package at ${PACKAGE_DIR}" >&2
