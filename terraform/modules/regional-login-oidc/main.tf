data "aws_caller_identity" "current" {}

locals {
  name          = "${var.regional_id}-login-oidc"
  bucket_name   = "${local.name}-${data.aws_caller_identity.current.account_id}"
  issuer_url    = "https://${aws_cloudfront_distribution.issuer.domain_name}"
  discovery_key = ".well-known/openid-configuration"
  jwks_key      = "keys.json"
  algorithm     = "RS256"

  tags = {
    Name      = local.name
    function  = "oidc"
    module    = "regional-login-oidc"
    ManagedBy = "terraform"
  }
}

resource "aws_kms_key" "signing" {
  description              = "AWS IAM login token signing key for ${var.regional_id}"
  customer_master_key_spec = "RSA_2048"
  key_usage                = "SIGN_VERIFY"
  deletion_window_in_days  = 7

  # Account administrators manage the key, but only the Platform API may sign
  # with it. The explicit deny is what enforces that: a bare root statement
  # would let any sufficiently privileged principal in the account mint cluster
  # tokens, which is the property the design relies on not being true.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AllowAccountAdministration"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "AllowSigningBySignerRoles"
        Effect    = "Allow"
        Principal = { AWS = var.signer_role_arns }
        Action    = ["kms:Sign", "kms:GetPublicKey"]
        Resource  = "*"
      },
      {
        Sid       = "DenySigningByAnyoneElse"
        Effect    = "Deny"
        Principal = "*"
        Action    = "kms:Sign"
        Resource  = "*"
        Condition = {
          ArnNotEquals = { "aws:PrincipalArn" = var.signer_role_arns }
        }
      },
    ]
  })

  tags = local.tags
}

data "aws_kms_public_key" "signing" {
  key_id = aws_kms_key.signing.key_id
}

locals {
  public_key  = data.aws_kms_public_key.signing.public_key
  spki_header = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA"
  spki_tail   = "IDAQAB"

  # The 33-byte RSA-2048 header ends on a base64 boundary. The exponent's
  # INTEGER tag (0x02) contributes four zero bits to the last modulus character.
  modulus_base64 = trimsuffix(trimprefix(local.public_key, local.spki_header), local.spki_tail)
}

resource "aws_s3_bucket" "issuer" {
  bucket        = local.bucket_name
  force_destroy = var.force_destroy
  tags          = merge(local.tags, { Name = local.bucket_name })
}

resource "aws_s3_bucket_public_access_block" "issuer" {
  bucket = aws_s3_bucket.issuer.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "issuer" {
  bucket = aws_s3_bucket.issuer.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "issuer" {
  bucket = aws_s3_bucket.issuer.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_policy" "issuer" {
  bucket     = aws_s3_bucket.issuer.id
  depends_on = [aws_s3_bucket_public_access_block.issuer]

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [aws_s3_bucket.issuer.arn, "${aws_s3_bucket.issuer.arn}/*"]
        Condition = {
          Bool = { "aws:SecureTransport" = "false" }
        }
      },
      {
        Sid       = "AllowCloudFrontOAC"
        Effect    = "Allow"
        Principal = { Service = "cloudfront.amazonaws.com" }
        Action    = "s3:GetObject"
        Resource = [
          "${aws_s3_bucket.issuer.arn}/${local.discovery_key}",
          "${aws_s3_bucket.issuer.arn}/${local.jwks_key}",
        ]
        Condition = {
          StringEquals = { "AWS:SourceArn" = aws_cloudfront_distribution.issuer.arn }
        }
      },
    ]
  })
}

resource "aws_cloudfront_origin_access_control" "issuer" {
  name                              = local.name
  description                       = "Regional AWS IAM login OIDC origin"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

resource "aws_cloudfront_distribution" "issuer" {
  enabled     = true
  comment     = "Regional AWS IAM login OIDC issuer for ${var.regional_id}"
  price_class = "PriceClass_100"

  origin {
    domain_name              = aws_s3_bucket.issuer.bucket_regional_domain_name
    origin_id                = "login-oidc-s3"
    origin_access_control_id = aws_cloudfront_origin_access_control.issuer.id
  }

  default_cache_behavior {
    target_origin_id       = "login-oidc-s3"
    viewer_protocol_policy = "https-only"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]

    forwarded_values {
      query_string = false

      cookies {
        forward = "none"
      }
    }

    min_ttl     = 0
    default_ttl = 0
    max_ttl     = 0
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }

  tags = local.tags
}

resource "aws_s3_object" "jwks" {
  bucket       = aws_s3_bucket.issuer.id
  key          = local.jwks_key
  content_type = "application/json"
  tags         = local.tags
  depends_on = [
    aws_s3_bucket_policy.issuer,
    aws_s3_bucket_server_side_encryption_configuration.issuer,
    aws_s3_bucket_versioning.issuer,
  ]

  lifecycle {
    precondition {
      # A 2048-bit odd modulus has its high and low bits set. In unpadded
      # base64 it has 342 characters and ends in Q or w.
      condition = (
        startswith(local.public_key, local.spki_header) &&
        endswith(local.public_key, local.spki_tail) &&
        can(regex("^[g-z0-9+/][A-Za-z0-9+/]{340}[Qw]$", local.modulus_base64))
      )
      error_message = "Expected a KMS RSA-2048 SubjectPublicKeyInfo with exponent 65537."
    }
  }

  content = jsonencode({
    keys = [{
      kty = "RSA"
      use = "sig"
      alg = local.algorithm
      kid = aws_kms_key.signing.key_id
      n   = replace(replace(local.modulus_base64, "+", "-"), "/", "_")
      e   = "AQAB"
    }]
  })
}

resource "aws_s3_object" "discovery" {
  bucket       = aws_s3_bucket.issuer.id
  key          = local.discovery_key
  content_type = "application/json"
  tags         = local.tags

  content = jsonencode({
    issuer                                = local.issuer_url
    jwks_uri                              = "${local.issuer_url}/${aws_s3_object.jwks.key}"
    id_token_signing_alg_values_supported = [local.algorithm]
    response_types_supported              = ["id_token"]
    subject_types_supported               = ["public"]
  })
}
