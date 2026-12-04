#!/usr/bin/env bash
# Run a hypershift-conformance command inside the CI image, the way Prow runs it:
# plain aws CLI (no proxy wrappers), CI tool versions, static rrp-* credentials.
#
#   HYPERSHIFT_EKS_CONTAINER=1 make hypershift-eks-mc-up ID=t1 ...     (via the Makefile)
#   scripts/hypershift-conformance/container.sh ./scripts/hypershift-conformance/mc.sh up
#
# Credentials: the host rrp-* profiles (AWS_CONFIG_FILE, e.g. from
# aws-config-local.sh) are resolved on the host to static, short-lived (1h) keys
# and mounted read-only, the same shape as the Prow aws_config. Host-side
# resolution uses HYPERSHIFT_EKS_HOST_AWS when set (path to a plain aws binary), so a
# proxy-wrapped aws on PATH is never used.
#
# Only the profiles in HYPERSHIFT_EKS_PROFILES are resolved (default: all four;
# "none" skips AWS credentials). The Makefile sets the list each target needs.
#
# Inputs: AWS_CONFIG_FILE, REGION (default us-east-1), CONTAINER_ENGINE,
#         HYPERSHIFT_EKS_PROFILES,
#         HYPERSHIFT_EKS_CI_IMAGE (default rosa-regional-ci, built from ci/Containerfile),
#         HYPERSHIFT_EKS_HOST_AWS; ID, REPO, BRANCH, HO_IMAGE, RELEASE_IMAGE, CPO_IMAGE,
#         HC_NAME, TEST_* and HYPERSHIFT_EKS_* are passed through; the
#         HYPERSHIFT_EKS_PULL_SECRET file is mounted read-only.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# Resolve a relative aws override against the caller's directory, before cd.
[[ -z "${HYPERSHIFT_EKS_HOST_AWS:-}" ]] || HYPERSHIFT_EKS_HOST_AWS="$(realpath -m "$HYPERSHIFT_EKS_HOST_AWS")"
cd "$ROOT"

CONTAINER_ENGINE="${CONTAINER_ENGINE:-$(command -v podman 2>/dev/null || command -v docker 2>/dev/null || true)}"
CI_IMAGE="${HYPERSHIFT_EKS_CI_IMAGE:-rosa-regional-ci}"
REGION="${REGION:-us-east-1}"
# shellcheck source=../dev/env-common.sh
source "${ROOT}/scripts/dev/env-common.sh"

PROFILES="${HYPERSHIFT_EKS_PROFILES:-rrp-central rrp-rc rrp-mc rrp-customer}"

[[ $# -gt 0 ]] || die "usage: $(basename "$0") <command> [args...]"
[[ "$PROFILES" == none || -n "${AWS_CONFIG_FILE:-}" ]] || \
    die "AWS_CONFIG_FILE is not set; run: eval \"\$(scripts/hypershift-conformance/aws-config-local.sh)\""

_host_bin=""
cleanup() { rm -rf "${_CONTAINER_CONFIG:-}" "${_host_bin:-}"; }
trap cleanup EXIT

if [[ -n "${HYPERSHIFT_EKS_HOST_AWS:-}" ]]; then
    [[ -x "$HYPERSHIFT_EKS_HOST_AWS" ]] || die "HYPERSHIFT_EKS_HOST_AWS is not executable: ${HYPERSHIFT_EKS_HOST_AWS}"
    _host_bin="$(mktemp -d)"
    ln -s "$HYPERSHIFT_EKS_HOST_AWS" "${_host_bin}/aws"
    PATH="${_host_bin}:${PATH}"
fi

ensure_image
_CONTAINER_AWS_FLAGS=""
if [[ "$PROFILES" != none ]]; then
    specs=()
    for p in $PROFILES; do
        [[ "$p" =~ ^rrp-(central|rc|mc|customer)$ ]] || die "unknown profile in HYPERSHIFT_EKS_PROFILES: ${p}"
        specs+=("${p} ${p} ${REGION}")
    done
    write_container_config "${specs[@]}" >&2
fi

env_flags=(-e "REGION=${REGION}")
for v in ID REPO BRANCH HO_IMAGE RELEASE_IMAGE CPO_IMAGE HC_NAME TEST_SUITE TEST_SKIPS TEST_ARGS; do
    [[ -n "${!v:-}" ]] && env_flags+=(-e "${v}=${!v}")
done
# Handoff and artifact dirs: only the repo is mounted (at /workspace), so map
# paths inside it and reject others instead of silently using the defaults.
for v in SHARED_DIR ARTIFACT_DIR; do
    [[ -n "${!v:-}" ]] || continue
    _abs="$(realpath -m "${!v}")"
    [[ "$_abs" == "$ROOT" || "$_abs" == "$ROOT"/* ]] || \
        die "${v}=${!v} is outside the repository; container mode only mounts ${ROOT}"
    env_flags+=(-e "${v}=/workspace${_abs#"$ROOT"}")
done
while IFS='=' read -r name _; do
    env_flags+=(-e "$name")
done < <(env | grep -E '^HYPERSHIFT_EKS_' | grep -vE '^HYPERSHIFT_EKS_(HOST_AWS|CI_IMAGE|PULL_SECRET|PROFILES)=' || true)

# Host pull secret file -> read-only mount inside the container.
mount_flags=()
if [[ -n "${HYPERSHIFT_EKS_PULL_SECRET:-}" ]]; then
    [[ -r "$HYPERSHIFT_EKS_PULL_SECRET" ]] || die "HYPERSHIFT_EKS_PULL_SECRET is not readable: ${HYPERSHIFT_EKS_PULL_SECRET}"
    mount_flags+=(-v "${HYPERSHIFT_EKS_PULL_SECRET}:/tmp/pull-secret.json:ro,z")
    env_flags+=(-e "HYPERSHIFT_EKS_PULL_SECRET=/tmp/pull-secret.json")
fi

tty_flags=()
[[ -t 0 && -t 1 ]] && tty_flags=(-t)

# _CONTAINER_AWS_FLAGS is a flag string from env-common.sh (intentionally split).
# shellcheck disable=SC2086
# --init: a minimal init runs as PID 1 and forwards signals; the script as PID 1
# would ignore SIGINT/SIGTERM, so Ctrl-C had no effect.
"$CONTAINER_ENGINE" run --rm --init "${tty_flags[@]}" \
    -v "${ROOT}:/workspace:z" -w /workspace \
    "${mount_flags[@]}" \
    ${_CONTAINER_AWS_FLAGS} \
    "${env_flags[@]}" \
    "$CI_IMAGE" "$@"
