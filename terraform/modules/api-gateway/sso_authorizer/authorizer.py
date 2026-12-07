"""API Gateway REQUEST authorizer for the Red Hat SSO Platform API route."""

from __future__ import annotations

import json
import logging
import math
import os
import re
import time
import urllib.error
import urllib.request
from typing import Any
from urllib.parse import urlparse

import jwt
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.rsa import RSAPublicKey

logger = logging.getLogger()
logger.setLevel(logging.INFO)

DEFAULT_ISSUER = "https://sso.redhat.com/auth/realms/redhat-external"
DEFAULT_BOP_BASE_URL = DEFAULT_ISSUER
DEFAULT_ALLOWLIST_PARAMETER = "/infra/allowed_org_ids"
REQUIRED_AUDIENCE = "cloud-services"
ALLOWED_ALGORITHMS = ["RS256"]
_ORG_ID_RE = re.compile(r"^[0-9]+$")
_ACCOUNT_ID_RE = re.compile(r"^[0-9]{12}$")
_IAM_NAME_RE = re.compile(r"^[A-Za-z0-9+=,.@_-]{1,64}$")

_public_key: RSAPublicKey | None = None
_public_key_fetched_at = 0.0
_allowed_org_ids: frozenset[str] | None = None
_allowlist_fetched_at = 0.0


class AuthorizerDependencyError(RuntimeError):
    """A trusted key or required allowlist could not be loaded safely."""


class InvalidRequest(ValueError):
    """An authenticated request contains an unsupported identity selector."""


def _positive_int_env(name: str, default: int, minimum: int, maximum: int) -> int:
    raw = os.environ.get(name, str(default))
    try:
        value = int(raw)
    except (TypeError, ValueError) as exc:
        raise AuthorizerDependencyError(f"invalid {name} configuration") from exc
    if not minimum <= value <= maximum:
        raise AuthorizerDependencyError(f"invalid {name} configuration")
    return value


def _bop_key_url() -> str:
    base_url = os.environ.get("BOP_BASE_URL", DEFAULT_BOP_BASE_URL).rstrip("/")
    parsed = urlparse(base_url)
    if parsed.scheme != "https" or parsed.hostname != "sso.redhat.com" or parsed.path != "/auth/realms/redhat-external":
        raise AuthorizerDependencyError("invalid BOP base URL configuration")
    return f"{base_url}/v1/jwt"


def _load_public_key(body: bytes) -> RSAPublicKey:
    """Load RSA PEM either directly or from the BOP JSON key response."""
    try:
        text = body.decode("utf-8").strip()
        if not text.startswith("-----BEGIN"):
            response = json.loads(text)
            if not isinstance(response, dict):
                raise ValueError("BOP response must be a JSON object or PEM")
            text = next(
                (
                    response[field]
                    for field in ("public_key", "publicKey", "key")
                    if isinstance(response.get(field), str)
                ),
                "",
            ).strip()
        if not text.startswith(("-----BEGIN PUBLIC KEY-----", "-----BEGIN RSA PUBLIC KEY-----")):
            raise ValueError("BOP response does not contain a SubjectPublicKeyInfo PEM")
        key = serialization.load_pem_public_key(text.encode("utf-8"))
        if not isinstance(key, RSAPublicKey) or key.key_size < 2048:
            raise ValueError("BOP key must be an RSA public key of at least 2048 bits")
        return key
    except (UnicodeDecodeError, json.JSONDecodeError, KeyError, TypeError, ValueError) as exc:
        raise AuthorizerDependencyError("trusted BOP key response is invalid") from exc


def _fetch_public_key() -> RSAPublicKey:
    request = urllib.request.Request(
        _bop_key_url(),
        headers={"Accept": "application/json, application/x-pem-file, text/plain"},
        method="GET",
    )
    try:
        with urllib.request.urlopen(request, timeout=5) as response:
            body = response.read(65537)
            if response.geturl() != request.full_url:
                raise AuthorizerDependencyError("trusted BOP key endpoint redirected")
        if len(body) > 65536:
            raise AuthorizerDependencyError("trusted BOP key response is too large")
        return _load_public_key(body)
    except AuthorizerDependencyError:
        raise
    except (OSError, urllib.error.URLError, TimeoutError) as exc:
        raise AuthorizerDependencyError("could not refresh trusted BOP key") from exc


def _get_public_key() -> RSAPublicKey:
    global _public_key, _public_key_fetched_at

    ttl = _positive_int_env("BOP_KEY_CACHE_TTL_SECONDS", 3600, 60, 86400)
    now = time.monotonic()
    if _public_key is not None and now - _public_key_fetched_at < ttl:
        return _public_key

    # An expired key is not used if the synchronous refresh fails.
    _public_key = None
    _public_key_fetched_at = 0.0
    refreshed_key = _fetch_public_key()
    _public_key = refreshed_key
    _public_key_fetched_at = time.monotonic()
    return refreshed_key


def _validate_allowlist(value: str) -> frozenset[str]:
    try:
        entries = json.loads(value)
    except (TypeError, json.JSONDecodeError) as exc:
        raise AuthorizerDependencyError("SSM organization allowlist is not valid JSON") from exc
    if (
        not isinstance(entries, list)
        or not entries
        or any(not isinstance(entry, str) or not _ORG_ID_RE.fullmatch(entry) for entry in entries)
    ):
        raise AuthorizerDependencyError("SSM organization allowlist must be a non-empty array of string IDs")
    return frozenset(entries)


def _get_ssm_client() -> Any:
    import boto3
    from botocore.config import Config

    return boto3.client(
        "ssm",
        config=Config(
            connect_timeout=2,
            read_timeout=3,
            retries={"max_attempts": 1},
        ),
    )


def _get_allowed_org_ids() -> frozenset[str]:
    global _allowed_org_ids, _allowlist_fetched_at

    ttl = _positive_int_env("ALLOWLIST_CACHE_TTL_SECONDS", 60, 1, 3600)
    now = time.monotonic()
    if _allowed_org_ids is not None and now - _allowlist_fetched_at < ttl:
        return _allowed_org_ids

    _allowed_org_ids = None
    _allowlist_fetched_at = 0.0
    parameter_name = os.environ.get("ALLOWLIST_PARAMETER_NAME", DEFAULT_ALLOWLIST_PARAMETER)
    try:
        response = _get_ssm_client().get_parameter(Name=parameter_name, WithDecryption=False)
        value = response["Parameter"]["Value"]
        allowed = _validate_allowlist(value)
    except AuthorizerDependencyError:
        raise
    except Exception as exc:  # AWS SDK exceptions and malformed SSM responses fail closed.
        raise AuthorizerDependencyError("could not load SSM organization allowlist") from exc

    _allowed_org_ids = allowed
    _allowlist_fetched_at = time.monotonic()
    return allowed


def _parse_supported_arn(caller_arn: str) -> tuple[str, str]:
    """Return (canonical ARN, account ID) for backend-supported identities."""
    fields = caller_arn.split(":", 5)
    if len(fields) != 6:
        raise InvalidRequest("unsupported caller ARN")
    arn_prefix, partition, service, region, account_id, resource = fields
    if arn_prefix != "arn" or partition != "aws" or region or not _ACCOUNT_ID_RE.fullmatch(account_id):
        raise InvalidRequest("unsupported caller ARN")

    parts = resource.split("/")
    if service == "iam" and parts[0] == "user" and len(resource) <= 512:
        if len(parts) < 2 or any(not _IAM_NAME_RE.fullmatch(part) or part in (".", "..") for part in parts[1:]):
            raise InvalidRequest("unsupported caller ARN")
    elif service == "sts" and parts[0] == "assumed-role":
        if len(parts) != 3 or any(not _IAM_NAME_RE.fullmatch(part) for part in parts[1:]):
            raise InvalidRequest("unsupported caller ARN")
    else:
        raise InvalidRequest("unsupported caller ARN")
    return caller_arn, account_id


def _header(headers: Any, name: str) -> str | None:
    if not isinstance(headers, dict):
        return None
    for key, value in headers.items():
        if isinstance(key, str) and key.lower() == name.lower() and isinstance(value, str):
            return value
    return None


def _decode_org_id(token: str) -> str:
    issuer = os.environ.get("RH_SSO_ISSUER", DEFAULT_ISSUER)
    audience_required = os.environ.get("RH_SSO_AUDIENCE", REQUIRED_AUDIENCE)
    if issuer != DEFAULT_ISSUER or audience_required != REQUIRED_AUDIENCE:
        raise AuthorizerDependencyError("invalid RH SSO issuer or audience configuration")
    # Reject malformed tokens and unsupported algorithms before making a
    # network call. The unverified header is only a rejection hint; key
    # selection and cryptographic verification still use the pinned BOP key.
    header = jwt.get_unverified_header(token)
    if header.get("alg") not in ALLOWED_ALGORITHMS:
        raise jwt.InvalidAlgorithmError("unsupported signing algorithm")
    try:
        claims = jwt.decode(
            token,
            _get_public_key(),
            algorithms=ALLOWED_ALGORITHMS,
            issuer=issuer,
            options={"require": ["exp", "iss", "aud", "org_id"], "verify_aud": False},
        )
        audience = claims.get("aud")
        if not isinstance(audience, list) or audience_required not in audience:
            raise jwt.InvalidAudienceError("required audience is missing")
        for claim in ("exp", "nbf"):
            value = claims.get(claim)
            if claim in claims and (isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value)):
                raise jwt.InvalidTokenError(f"invalid {claim} claim")
        org_id = claims.get("org_id")
        if not isinstance(org_id, str) or not _ORG_ID_RE.fullmatch(org_id):
            raise jwt.InvalidTokenError("invalid organization claim")
        return org_id
    except jwt.InvalidTokenError:
        raise


def _policy(effect: str, resource: str, org_id: str = "unauthenticated", context: dict[str, str] | None = None) -> dict[str, Any]:
    statement: dict[str, Any] = {
        "Action": "execute-api:Invoke",
        "Effect": effect,
        "Resource": resource,
    }
    result: dict[str, Any] = {
        "principalId": org_id,
        "policyDocument": {"Version": "2012-10-17", "Statement": [statement]},
    }
    if context:
        result["context"] = context
    return result


def handler(event: dict[str, Any], _context: Any) -> dict[str, Any]:
    """Authorize one API Gateway method invocation; result caching is disabled."""
    method_arn = event.get("methodArn")
    if not isinstance(method_arn, str) or not method_arn:
        raise AuthorizerDependencyError("API Gateway authorizer event is malformed")

    headers = event.get("headers", {})
    authorization = _header(headers, "X-RH-SSO-Authorization")
    if not authorization:
        # API Gateway maps this exact exception to 401 Unauthorized.
        raise Exception("Unauthorized")
    scheme, separator, token = authorization.partition(" ")
    if not separator or scheme.lower() != "bearer" or not token.strip() or " " in token.strip():
        return _policy("Deny", method_arn)

    caller_arn = _header(headers, "X-Amz-Caller-Arn")
    try:
        canonical_arn, account_id = _parse_supported_arn(caller_arn or "")
    except InvalidRequest:
        return _policy("Deny", method_arn)

    try:
        org_id = _decode_org_id(token.strip())
    except jwt.InvalidTokenError:
        return _policy("Deny", method_arn)

    # SSM/key retrieval failures are raised as dependency errors. They are never
    # converted into an allow or a stale-cache fallback.
    if org_id not in _get_allowed_org_ids():
        return _policy("Deny", method_arn)

    return _policy(
        "Allow",
        method_arn,
        org_id,
        {"orgId": org_id, "callerArn": canonical_arn, "accountId": account_id},
    )
