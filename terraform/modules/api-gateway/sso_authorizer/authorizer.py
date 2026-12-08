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
from http.cookies import CookieError, SimpleCookie
from typing import Any

import jwt
from cryptography.hazmat.primitives.asymmetric.rsa import RSAPublicKey

logger = logging.getLogger()
logger.setLevel(logging.INFO)

SSO_ENVIRONMENTS = {
    "production": {
        "issuer": "https://sso.redhat.com/auth/realms/redhat-external",
        "jwks_url": "https://sso.redhat.com/auth/realms/redhat-external/protocol/openid-connect/certs",
    },
    "stage": {
        "issuer": "https://sso.stage.redhat.com/auth/realms/redhat-external",
        "jwks_url": "https://sso.stage.redhat.com/auth/realms/redhat-external/protocol/openid-connect/certs",
    },
}
DEFAULT_SSO_ENVIRONMENT = "production"
DEFAULT_ISSUER = SSO_ENVIRONMENTS[DEFAULT_SSO_ENVIRONMENT]["issuer"]
DEFAULT_JWKS_URL = SSO_ENVIRONMENTS[DEFAULT_SSO_ENVIRONMENT]["jwks_url"]
DEFAULT_ALLOWLIST_PARAMETER = "/infra/allowed_org_ids"
REQUIRED_AUDIENCE = "cloud-services"
ALLOWED_ALGORITHMS = ["RS256"]
_ORG_ID_RE = re.compile(r"^[0-9]+$")
_ACCOUNT_ID_RE = re.compile(r"^[0-9]{12}$")
_IAM_NAME_RE = re.compile(r"^[A-Za-z0-9+=,.@_-]{1,64}$")
_KID_RE = re.compile(r"^[A-Za-z0-9._-]{1,256}$")

_public_keys: dict[str, RSAPublicKey] | None = None
_public_keys_fetched_at = 0.0
_unknown_kid_refresh_at = 0.0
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


def _sso_endpoints() -> dict[str, str]:
    environment = os.environ.get("RH_SSO_ENVIRONMENT", DEFAULT_SSO_ENVIRONMENT)
    try:
        return SSO_ENVIRONMENTS[environment]
    except KeyError as exc:
        raise AuthorizerDependencyError("invalid RH SSO environment configuration") from exc


def _jwks_url() -> str:
    return _sso_endpoints()["jwks_url"]


def _load_public_keys(body: bytes) -> dict[str, RSAPublicKey]:
    """Load the trusted RS256 signing keys from the Red Hat JWKS document."""
    try:
        jwks = json.loads(body.decode("utf-8"))
        if not isinstance(jwks, dict) or not isinstance(jwks.get("keys"), list):
            raise ValueError("JWKS response must contain a keys array")

        public_keys: dict[str, RSAPublicKey] = {}
        for jwk_data in jwks["keys"]:
            if not isinstance(jwk_data, dict):
                continue
            if jwk_data.get("kty") != "RSA" or jwk_data.get("alg") != "RS256" or jwk_data.get("use") not in (None, "sig"):
                continue

            kid = jwk_data.get("kid")
            if not isinstance(kid, str) or not _KID_RE.fullmatch(kid) or kid in public_keys:
                raise ValueError("JWKS contains a missing, malformed, or duplicate signing key ID")
            key = jwt.PyJWK.from_dict(jwk_data, algorithm="RS256").key
            if not isinstance(key, RSAPublicKey) or key.key_size < 2048:
                raise ValueError("JWKS signing key must be RSA with at least 2048 bits")
            public_keys[kid] = key

        if not public_keys:
            raise ValueError("JWKS contains no usable RS256 signing keys")
        return public_keys
    except Exception as exc:
        raise AuthorizerDependencyError("trusted RH SSO JWKS response is invalid") from exc


def _fetch_public_keys() -> dict[str, RSAPublicKey]:
    request = urllib.request.Request(
        _jwks_url(),
        headers={"Accept": "application/json"},
        method="GET",
    )
    try:
        with urllib.request.urlopen(request, timeout=5) as response:
            body = response.read(262145)
            if response.geturl() != request.full_url:
                raise AuthorizerDependencyError("trusted RH SSO JWKS endpoint redirected")
        if len(body) > 262144:
            raise AuthorizerDependencyError("trusted RH SSO JWKS response is too large")
        return _load_public_keys(body)
    except AuthorizerDependencyError:
        raise
    except urllib.error.HTTPError as exc:
        logger.error("Trusted RH SSO JWKS endpoint returned HTTP status %d", exc.code)
        raise AuthorizerDependencyError("could not refresh trusted RH SSO JWKS") from exc
    except (OSError, urllib.error.URLError, TimeoutError) as exc:
        logger.error("Trusted RH SSO JWKS request failed (%s)", type(exc).__name__)
        raise AuthorizerDependencyError("could not refresh trusted RH SSO JWKS") from exc


def _get_public_key(kid: str) -> RSAPublicKey:
    global _public_keys, _public_keys_fetched_at, _unknown_kid_refresh_at

    ttl = _positive_int_env("JWKS_CACHE_TTL_SECONDS", 3600, 60, 86400)
    now = time.monotonic()
    cache_fresh = _public_keys is not None and now - _public_keys_fetched_at < ttl
    if cache_fresh and kid in _public_keys:
        return _public_keys[kid]

    if cache_fresh:
        # An unknown kid can be a legitimate rotation, but must not trigger an
        # outbound fetch on every attacker-controlled request.
        refresh_interval = _positive_int_env("UNKNOWN_KID_REFRESH_INTERVAL_SECONDS", 30, 1, 300)
        if now - _unknown_kid_refresh_at < refresh_interval:
            raise jwt.InvalidTokenError("unknown signing key ID")
        _unknown_kid_refresh_at = now
    else:
        # An expired set is not used if the synchronous refresh fails.
        _public_keys = None
        _public_keys_fetched_at = 0.0
        _unknown_kid_refresh_at = 0.0

    refreshed_keys = _fetch_public_keys()
    _public_keys = refreshed_keys
    _public_keys_fetched_at = time.monotonic()
    if kid not in refreshed_keys:
        raise jwt.InvalidTokenError("unknown signing key ID")
    return refreshed_keys[kid]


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
    except AuthorizerDependencyError as exc:
        logger.error("SSO allowlist configuration is invalid (error_type=%s)", type(exc).__name__)
        raise
    except Exception as exc:  # AWS SDK exceptions and malformed SSM responses fail closed.
        error_code = "unknown"
        error_response = getattr(exc, "response", None)
        if isinstance(error_response, dict):
            error = error_response.get("Error")
            if isinstance(error, dict) and isinstance(error.get("Code"), str):
                error_code = error["Code"]
        logger.error(
            "SSO allowlist lookup failed (error_type=%s, error_code=%s)",
            type(exc).__name__,
            error_code,
        )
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


def _cookie(headers: Any, name: str) -> str | None:
    cookie_header = _header(headers, "Cookie")
    if not cookie_header:
        return None

    # Reject duplicate token-cookie names rather than relying on parser-specific
    # first/last-value behavior when multiple cookies are supplied.
    occurrences = 0
    for part in cookie_header.split(";"):
        cookie_name, separator, _value = part.strip().partition("=")
        if separator and cookie_name.strip() == name:
            occurrences += 1
    if occurrences != 1:
        return None

    parsed = SimpleCookie()
    try:
        parsed.load(cookie_header)
    except CookieError:
        return None
    morsel = parsed.get(name)
    if morsel is None:
        return None
    return morsel.value


def _request_token(headers: Any) -> tuple[str | None, bool]:
    """Return (token, malformed_authorization); Bearer takes precedence over cookie."""
    authorization = _header(headers, "Authorization")
    if authorization is not None:
        parts = authorization.strip().split()
        if len(parts) != 2 or parts[0].lower() != "bearer" or not parts[1]:
            return None, True
        return parts[1], False

    return _cookie(headers, "cs_jwt"), False


def _decode_org_id(token: str) -> str:
    issuer = _sso_endpoints()["issuer"]
    audience_required = os.environ.get("RH_SSO_AUDIENCE", REQUIRED_AUDIENCE)
    if audience_required != REQUIRED_AUDIENCE:
        raise AuthorizerDependencyError("invalid RH SSO audience configuration")
    # Reject malformed tokens and unsupported algorithms before making a
    # network call. The unverified header is only a rejection hint; key
    # selection comes from the trusted JWKS and the signature is verified below.
    header = jwt.get_unverified_header(token)
    if header.get("alg") not in ALLOWED_ALGORITHMS:
        raise jwt.InvalidAlgorithmError("unsupported signing algorithm")
    kid = header.get("kid")
    if not isinstance(kid, str) or not _KID_RE.fullmatch(kid):
        raise jwt.InvalidTokenError("missing or malformed signing key ID")
    try:
        claims = jwt.decode(
            token,
            _get_public_key(kid),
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


def _request_id(event: dict[str, Any]) -> str:
    request_context = event.get("requestContext")
    request_id = request_context.get("requestId") if isinstance(request_context, dict) else None
    if not isinstance(request_id, str) or not request_id:
        return "unknown"
    return request_id


def _log_denial(event: dict[str, Any], reason: str) -> None:
    """Log a safe denial category and gateway request ID, never request data."""
    logger.info("SSO authorizer denied (reason=%s, request_id=%s)", reason, _request_id(event))


def _log_allow(event: dict[str, Any], org_id: str, caller_arn: str) -> None:
    """Log approved identity context, never token or cookie data."""
    logger.info(
        "SSO authorizer allowed (org_id=%s, caller_arn=%s, request_id=%s)",
        org_id,
        caller_arn,
        _request_id(event),
    )


def handler(event: dict[str, Any], _context: Any) -> dict[str, Any]:
    """Authorize one API Gateway method invocation; result caching is disabled."""
    method_arn = event.get("methodArn")
    if not isinstance(method_arn, str) or not method_arn:
        raise AuthorizerDependencyError("API Gateway authorizer event is malformed")

    headers = event.get("headers", {})
    token, malformed_authorization = _request_token(headers)
    if malformed_authorization:
        _log_denial(event, "malformed_authorization_header")
        return _policy("Deny", method_arn)
    if not token:
        _log_denial(event, "missing_or_ambiguous_token")
        # API Gateway maps this exact exception to 401 Unauthorized.
        raise Exception("Unauthorized")
    if " " in token.strip() or not token.strip():
        _log_denial(event, "malformed_token_format")
        return _policy("Deny", method_arn)

    caller_arn = _header(headers, "X-Amz-Caller-Arn")
    try:
        canonical_arn, account_id = _parse_supported_arn(caller_arn or "")
    except InvalidRequest:
        _log_denial(event, "unsupported_caller_arn")
        return _policy("Deny", method_arn)

    try:
        org_id = _decode_org_id(token.strip())
    except jwt.InvalidTokenError:
        _log_denial(event, "token_invalid")
        return _policy("Deny", method_arn)

    # SSM/key retrieval failures are raised as dependency errors. They are never
    # converted into an allow or a stale-cache fallback.
    if org_id not in _get_allowed_org_ids():
        _log_denial(event, "organization_not_allowlisted")
        return _policy("Deny", method_arn)

    _log_allow(event, org_id, canonical_arn)
    return _policy(
        "Allow",
        method_arn,
        org_id,
        {"orgId": org_id, "callerArn": canonical_arn, "accountId": account_id},
    )
