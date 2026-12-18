# Public SPKI fixture and its modulus were exported independently with OpenSSL.
mock_provider "aws" {
  mock_resource "aws_kms_key" {
    defaults = { key_id = "0a8e34a0-1310-420a-8145-98d614a1a638" }
  }

  mock_data "aws_kms_public_key" {
    defaults = {
      public_key = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAuSoJRPyGcjHJ1wdsBOCTtoqiO05ZH7T4s7TqsKMuULw7WW9LgcNcU9IP5UYr4Vhkp/ZyqJMndbPlPAa8tl7v18bzI+XyuCQ+cUHmyWwEMGG2V20fHA0g2KlwHJuz8ZYP9ZbCkQxg4V4CqPSgKZBl/FuXTamPHO64Qr7ZUdrssuctFFGr3x9mlYe5kS89rdamn91+U1jRnWqb2HN2t8GceUptfG/TdwiQE9UtAq/B/ncXjJoajymP8K8+3wm9jVzxGH4S8+G12OBHNZBtd3qFx59UIB7Cgp0hy/xTA2UnsrgX+JJiHXvP4jk9yEu6Hh3pEhLs88rDbslui3lUSxI7ZQIDAQAB"
    }
  }
}

variables {
  regional_id      = "test-regional"
  signer_role_arns = ["arn:aws:iam::111111111111:role/platform-api"]
}

run "publish_rsa_jwk" {
  module {
    source = "../../modules/regional-login-oidc"
  }

  assert {
    condition = jsondecode(aws_s3_object.jwks.content).keys[0] == {
      kty = "RSA"
      use = "sig"
      alg = "RS256"
      kid = aws_kms_key.signing.key_id
      n   = "uSoJRPyGcjHJ1wdsBOCTtoqiO05ZH7T4s7TqsKMuULw7WW9LgcNcU9IP5UYr4Vhkp_ZyqJMndbPlPAa8tl7v18bzI-XyuCQ-cUHmyWwEMGG2V20fHA0g2KlwHJuz8ZYP9ZbCkQxg4V4CqPSgKZBl_FuXTamPHO64Qr7ZUdrssuctFFGr3x9mlYe5kS89rdamn91-U1jRnWqb2HN2t8GceUptfG_TdwiQE9UtAq_B_ncXjJoajymP8K8-3wm9jVzxGH4S8-G12OBHNZBtd3qFx59UIB7Cgp0hy_xTA2UnsrgX-JJiHXvP4jk9yEu6Hh3pEhLs88rDbslui3lUSxI7ZQ"
      e   = "AQAB"
    }
    error_message = "Expected the JWKS to contain the fixture's RSA public key."
  }
}

run "reject_unexpected_spki" {
  module {
    source = "../../modules/regional-login-oidc"
  }

  override_data {
    target = data.aws_kms_public_key.signing
    values = { public_key = "unexpected-key-format" }
  }

  expect_failures = [aws_s3_object.jwks]
}
