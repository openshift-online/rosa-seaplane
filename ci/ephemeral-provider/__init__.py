import os
import re

POLL_INTERVAL = 30
BUILD_TRIGGER_TIMEOUT = 600  # 10 minutes
BUILD_COMPLETION_TIMEOUT = 11400  # 190 minutes (10-minute margin over MC buildTimeout)
TARGET_ENVIRONMENT = "ephemeral"

# HyperShift conformance mode naming: eph-<prefix>-<ID>. HCP_CONFORMANCE_PREFIX
# overrides the default; the same default is HCP_CONFORMANCE_PREFIX_DEFAULT in the
# Makefile and the fallback in scripts/dev/ephemeral-env.sh; keep them in sync.
# Prow calls main.py directly, so it needs this default.
DEFAULT_CONFORMANCE_PREFIX = "eks-ci"
# eph-<prefix>-<ID> limit: keeps IAM role names within 64 and the OIDC bucket within 63.
MAX_CONFORMANCE_PREFIX_LEN = 19
_CONFORMANCE_PREFIX_RE = re.compile(r"[a-z0-9]+(-[a-z0-9]+)*")


def conformance_prefix() -> str:
    """Validated conformance prefix: HCP_CONFORMANCE_PREFIX, else eks-ci."""
    prefix = os.environ.get("HCP_CONFORMANCE_PREFIX") or DEFAULT_CONFORMANCE_PREFIX
    if not _CONFORMANCE_PREFIX_RE.fullmatch(prefix):
        raise ValueError(
            f"HCP_CONFORMANCE_PREFIX must be lowercase letters, digits and inner hyphens (got: {prefix!r})"
        )
    return prefix
