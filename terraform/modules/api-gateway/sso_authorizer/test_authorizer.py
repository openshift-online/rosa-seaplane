import json
import os
import time
import unittest
from unittest.mock import patch

import jwt
from cryptography.hazmat.primitives.asymmetric import rsa

import authorizer


ACCOUNT_ID = "123456789012"
USER_ARN = f"arn:aws:iam::{ACCOUNT_ID}:user/alice"
ROLE_SESSION_ARN = f"arn:aws:sts::{ACCOUNT_ID}:assumed-role/platform-reader/alice"
METHOD_ARN = "arn:aws:execute-api:us-east-1:123456789012:api123/prod/GET/sso/api/v0/live"
ISSUER = authorizer.DEFAULT_ISSUER


def make_keypair():
    return rsa.generate_private_key(public_exponent=65537, key_size=2048)


def make_jwks(public_key, kid="test-key"):
    jwk = jwt.algorithms.RSAAlgorithm.to_jwk(public_key, as_dict=True)
    jwk.update({"kid": kid, "alg": "RS256", "use": "sig"})
    return json.dumps({"keys": [jwk]}).encode("utf-8")


class FakeResponse:
    def __init__(self, body, url=authorizer.DEFAULT_JWKS_URL):
        self.body = body
        self.url = url

    def __enter__(self):
        return self

    def __exit__(self, *_args):
        return False

    def read(self, _limit):
        return self.body

    def geturl(self):
        return self.url


class AuthorizerTests(unittest.TestCase):
    def setUp(self):
        authorizer._public_keys = None
        authorizer._public_keys_fetched_at = 0
        authorizer._unknown_kid_refresh_at = 0
        authorizer._allowed_org_ids = None
        authorizer._allowlist_fetched_at = 0
        self.private_key = make_keypair()
        self.env = patch.dict(os.environ, {}, clear=True)
        self.env.start()
        self.addCleanup(self.env.stop)

    def token(self, signing_key=None, kid="test-key", **overrides):
        now = int(time.time())
        claims = {
            "iss": ISSUER,
            "aud": ["cloud-services", "another-client"],
            "org_id": "5432",
            "exp": now + 300,
            "nbf": now - 10,
        }
        claims.update(overrides)
        return jwt.encode(claims, signing_key or self.private_key, algorithm="RS256", headers={"kid": kid})

    def set_key_fetch(self, body=None):
        body = body or make_jwks(self.private_key.public_key())
        patcher = patch.object(
            authorizer.urllib.request,
            "urlopen",
            side_effect=lambda request, **_kwargs: FakeResponse(body, request.full_url),
        )
        mocked_urlopen = patcher.start()
        self.addCleanup(patcher.stop)
        return mocked_urlopen

    def set_ssm(self, value='["5432"]'):
        client = unittest.mock.Mock()
        client.get_parameter.return_value = {"Parameter": {"Value": value}}
        patcher = patch.object(authorizer, "_get_ssm_client", return_value=client)
        patcher.start()
        self.addCleanup(patcher.stop)
        return client

    def event(self, token=None, caller_arn=USER_ARN, authorization=None):
        headers = {"X-Amz-Caller-Arn": caller_arn}
        if token is not None:
            headers["Cookie"] = f"session=abc; cs_jwt={token}"
        if authorization is not None:
            headers["Authorization"] = authorization
        return {
            "methodArn": METHOD_ARN,
            "headers": headers,
            "requestContext": {"requestId": "test-request-id"},
        }

    def test_allows_valid_org_and_returns_backend_identity_context(self):
        self.set_key_fetch()
        ssm = self.set_ssm()

        token = self.token()
        with self.assertLogs(authorizer.logger, level="INFO") as captured:
            result = authorizer.handler(self.event(token), None)

        self.assertEqual(result["policyDocument"]["Statement"][0]["Effect"], "Allow")
        self.assertEqual(result["principalId"], "5432")
        self.assertEqual(result["context"], {"orgId": "5432", "callerArn": USER_ARN, "accountId": ACCOUNT_ID})
        ssm.get_parameter.assert_called_once_with(Name="/infra/allowed_org_ids", WithDecryption=False)
        logs = "\n".join(captured.output)
        self.assertIn("SSO authorizer allowed", logs)
        self.assertIn("org_id=5432", logs)
        self.assertIn(f"caller_arn={USER_ARN}", logs)
        self.assertIn("request_id=test-request-id", logs)
        self.assertNotIn(token, logs)

    def test_allows_assumed_role_session_arn(self):
        self.set_key_fetch()
        self.set_ssm()
        result = authorizer.handler(self.event(self.token(), ROLE_SESSION_ARN), None)
        self.assertEqual(result["context"]["callerArn"], ROLE_SESSION_ARN)

    def test_allows_bearer_authorization_without_cookie(self):
        self.set_key_fetch()
        self.set_ssm()
        token = self.token()

        result = authorizer.handler(self.event(authorization=f"Bearer {token}"), None)

        self.assertEqual(result["policyDocument"]["Statement"][0]["Effect"], "Allow")
        self.assertEqual(result["context"]["orgId"], "5432")
        self.assertNotIn(token, json.dumps(result))

    def test_bearer_authorization_takes_precedence_over_cookie(self):
        self.set_key_fetch()
        self.set_ssm()
        cookie_token = self.token(org_id="9999")
        bearer_token = self.token(org_id="5432")

        result = authorizer.handler(
            self.event(cookie_token, authorization=f"Bearer {bearer_token}"), None
        )

        self.assertEqual(result["policyDocument"]["Statement"][0]["Effect"], "Allow")
        self.assertEqual(result["context"]["orgId"], "5432")

    def test_malformed_bearer_is_denied_without_cookie_fallback(self):
        cookie_token = self.token()
        result = authorizer.handler(
            self.event(cookie_token, authorization="Bearer"), None
        )
        self.assertEqual(result["policyDocument"]["Statement"][0]["Effect"], "Deny")

    def test_unsupported_authorization_scheme_is_denied_without_cookie_fallback(self):
        cookie_token = self.token()
        result = authorizer.handler(
            self.event(cookie_token, authorization="Basic dXNlcjpwYXNz"), None
        )
        self.assertEqual(result["policyDocument"]["Statement"][0]["Effect"], "Deny")

    def test_stage_environment_uses_stage_issuer_and_jwks(self):
        os.environ["RH_SSO_ENVIRONMENT"] = "stage"
        key_fetch = self.set_key_fetch()
        self.set_ssm()

        self.assertEqual(
            authorizer.SSO_ENVIRONMENTS["stage"]["issuer"],
            "https://sso.stage.redhat.com/auth/realms/redhat-external",
        )
        self.assertEqual(
            authorizer.SSO_ENVIRONMENTS["stage"]["jwks_url"],
            "https://sso.stage.redhat.com/auth/realms/redhat-external/protocol/openid-connect/certs",
        )
        token = self.token(iss=authorizer.SSO_ENVIRONMENTS["stage"]["issuer"])
        result = authorizer.handler(self.event(token), None)

        self.assertEqual(result["policyDocument"]["Statement"][0]["Effect"], "Allow")
        request = key_fetch.call_args.args[0]
        self.assertEqual(request.full_url, authorizer.SSO_ENVIRONMENTS["stage"]["jwks_url"])

    def test_unrecognized_sso_environment_fails_closed(self):
        os.environ["RH_SSO_ENVIRONMENT"] = "other"
        with self.assertRaises(authorizer.AuthorizerDependencyError):
            authorizer.handler(self.event(self.token()), None)

    def test_missing_token_is_401(self):
        with self.assertRaisesRegex(Exception, "^Unauthorized$"):
            authorizer.handler(self.event(), None)

    def test_malformed_cookie_token_is_denied(self):
        result = authorizer.handler(self.event("not-a-bearer-token"), None)
        self.assertEqual(result["policyDocument"]["Statement"][0]["Effect"], "Deny")

    def test_missing_cookie_is_401(self):
        event = self.event()
        event["headers"]["Cookie"] = "session=abc"
        with self.assertRaisesRegex(Exception, "^Unauthorized$"):
            authorizer.handler(event, None)

    def test_duplicate_token_cookies_are_rejected(self):
        event = self.event()
        event["headers"]["Cookie"] = "cs_jwt=first; cs_jwt=second"
        with self.assertRaisesRegex(Exception, "^Unauthorized$"):
            authorizer.handler(event, None)

    def test_rejects_bad_claims(self):
        self.set_key_fetch()
        invalid_claims = [
            {"exp": int(time.time()) - 1},
            {"nbf": int(time.time()) + 120},
            {"iss": "https://example.invalid"},
            {"aud": "cloud-services"},
            {"aud": ["other"]},
            {"org_id": 5432},
            {"org_id": True},
            {"org_id": 54.32},
            {"org_id": None},
            {"org_id": "bad-org"},
        ]
        for claims in invalid_claims:
            with self.subTest(claims=claims):
                token = self.token(**claims)
                result = authorizer.handler(self.event(token), None)
                self.assertEqual(result["policyDocument"]["Statement"][0]["Effect"], "Deny")

    def test_rejects_wrong_signature_and_disallowed_algorithm(self):
        self.set_key_fetch()
        other_private = make_keypair()
        wrong_signature = jwt.encode(
            {"iss": ISSUER, "aud": ["cloud-services"], "org_id": "5432", "exp": int(time.time()) + 300},
            other_private,
            algorithm="RS256",
            headers={"kid": "test-key"},
        )
        none_algorithm = jwt.encode(
            {"iss": ISSUER, "aud": ["cloud-services"], "org_id": "5432", "exp": int(time.time()) + 300},
            key="",
            algorithm="none",
            headers={"kid": "test-key"},
        )
        for token in (wrong_signature, none_algorithm):
            result = authorizer.handler(self.event(token), None)
            self.assertEqual(result["policyDocument"]["Statement"][0]["Effect"], "Deny")

    def test_rejects_unsupported_or_malformed_arns(self):
        self.set_key_fetch()
        unsupported = [
            "arn:aws:iam::123456789012:role/not-allowed",
            "arn:aws:iam::123456789012:root",
            "arn:aws:sts::123456789012:assumed-role/path/role/session",
            "arn:aws-us-gov:iam::123456789012:user/alice",
            "arn:aws:iam:us-east-1:123456789012:user/alice",
            "arn:aws:iam::123456789012:user/../alice",
        ]
        for arn_value in unsupported:
            with self.subTest(arn=arn_value):
                result = authorizer.handler(self.event(self.token(), arn_value), None)
                self.assertEqual(result["policyDocument"]["Statement"][0]["Effect"], "Deny")

    def test_denies_org_not_on_allowlist(self):
        self.set_key_fetch()
        self.set_ssm('["9999"]')
        token = self.token()
        with self.assertLogs(authorizer.logger, level="INFO") as captured:
            result = authorizer.handler(self.event(token), None)
        self.assertEqual(result["policyDocument"]["Statement"][0]["Effect"], "Deny")
        logs = "\n".join(captured.output)
        self.assertIn("organization_not_allowlisted", logs)
        self.assertNotIn(token, logs)
        self.assertNotIn("5432", logs)
        self.assertNotIn(USER_ARN, logs)

    def test_bad_allowlist_and_ssm_failure_fail_closed(self):
        self.set_key_fetch()
        for value in ('', '{}', '[5432]', '["", "123"]'):
            with self.subTest(value=value):
                self.set_ssm(value)
                with self.assertRaises(authorizer.AuthorizerDependencyError):
                    authorizer.handler(self.event(self.token()), None)
                authorizer._allowed_org_ids = None
        client = self.set_ssm()
        client.get_parameter.side_effect = RuntimeError("SSM unavailable")
        with self.assertRaises(authorizer.AuthorizerDependencyError):
            authorizer.handler(self.event(self.token()), None)

    def test_allowlist_and_public_key_are_cached_until_ttl_expires(self):
        key_fetch = self.set_key_fetch()
        ssm = self.set_ssm()
        authorizer.handler(self.event(self.token()), None)
        authorizer.handler(self.event(self.token()), None)
        key_fetch.assert_called_once()
        ssm.get_parameter.assert_called_once()

    def test_expired_key_refreshes_and_refresh_failure_does_not_use_stale_key(self):
        self.set_key_fetch()
        self.set_ssm()
        authorizer.handler(self.event(self.token()), None)
        authorizer._public_keys_fetched_at = 0
        with patch.object(authorizer, "_fetch_public_keys", side_effect=authorizer.AuthorizerDependencyError("failed")):
            with self.assertRaises(authorizer.AuthorizerDependencyError):
                authorizer.handler(self.event(self.token()), None)
        self.assertIsNone(authorizer._public_keys)

    def test_invalid_key_response_fails_closed(self):
        with self.assertRaises(authorizer.AuthorizerDependencyError):
            authorizer._load_public_keys(b'{"keys": []}')

    def test_jwks_timeout_fails_closed(self):
        with patch.object(authorizer.urllib.request, "urlopen", side_effect=TimeoutError("timeout")):
            with self.assertRaises(authorizer.AuthorizerDependencyError):
                authorizer._get_public_key("test-key")

    def test_jwks_http_failure_logs_status_and_fails_closed(self):
        response = authorizer.urllib.error.HTTPError(
            authorizer.DEFAULT_JWKS_URL,
            403,
            "Forbidden",
            hdrs=None,
            fp=None,
        )
        with patch.object(authorizer.urllib.request, "urlopen", side_effect=response):
            with self.assertLogs(authorizer.logger, level="ERROR") as captured:
                with self.assertRaises(authorizer.AuthorizerDependencyError):
                    authorizer._get_public_key("test-key")
        self.assertIn("HTTP status 403", captured.output[0])

    def test_jwks_redirect_is_rejected(self):
        response = FakeResponse(make_jwks(self.private_key.public_key()), "https://example.invalid/key.pem")
        with patch.object(authorizer.urllib.request, "urlopen", return_value=response):
            with self.assertRaisesRegex(authorizer.AuthorizerDependencyError, "redirected"):
                authorizer._fetch_public_keys()

    def test_unknown_kid_refreshes_once_for_rotation_and_is_rate_limited(self):
        key_fetch = self.set_key_fetch()
        self.set_ssm()
        self.assertEqual(authorizer.handler(self.event(self.token()), None)["policyDocument"]["Statement"][0]["Effect"], "Allow")

        rotated_key = make_keypair()
        key_fetch.side_effect = None
        key_fetch.return_value = FakeResponse(make_jwks(rotated_key.public_key(), "rotated-key"))
        rotated_result = authorizer.handler(
            self.event(self.token(signing_key=rotated_key, kid="rotated-key")), None
        )
        self.assertEqual(rotated_result["policyDocument"]["Statement"][0]["Effect"], "Allow")
        self.assertEqual(key_fetch.call_count, 2)

        authorizer._unknown_kid_refresh_at = time.monotonic() - 31
        unknown_token = self.token(kid="attacker-controlled-key")
        for _ in range(2):
            denied = authorizer.handler(self.event(unknown_token), None)
            self.assertEqual(denied["policyDocument"]["Statement"][0]["Effect"], "Deny")
        self.assertEqual(key_fetch.call_count, 3)

    def test_allowlist_is_refreshed_after_its_cache_ttl(self):
        self.set_key_fetch()
        ssm = self.set_ssm()
        os.environ["ALLOWLIST_CACHE_TTL_SECONDS"] = "1"
        authorizer.handler(self.event(self.token()), None)
        authorizer._allowlist_fetched_at = time.monotonic() - 2
        authorizer.handler(self.event(self.token()), None)
        self.assertEqual(ssm.get_parameter.call_count, 2)

    def test_token_is_not_logged_or_forwarded_in_context(self):
        self.set_key_fetch()
        self.set_ssm()
        token = self.token()
        result = authorizer.handler(self.event(token), None)
        self.assertNotIn(token, json.dumps(result))
        self.assertNotIn("cookie", json.dumps(result).lower())


if __name__ == "__main__":
    unittest.main()
