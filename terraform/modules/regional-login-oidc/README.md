# regional-login-oidc

The OIDC issuer that hosted kube-apiservers validate AWS IAM login tokens against: an RSA-2048 signing key in KMS, a private S3 bucket behind CloudFront, and the two static documents an issuer serves (`/.well-known/openid-configuration` and `/keys.json`).

See [AWS IAM Authentication for Hosted Clusters](../../../docs/design/aws-iam-hosted-cluster-authentication.md).

## Who can sign

The key policy lets account administrators manage the key but **denies `kms:Sign` to everyone except `signer_role_arns`**. The explicit deny is the control: with only the usual root statement, any sufficiently privileged principal in the account could mint cluster credentials.

## Why there is a Python script

`rsa_jwk.py` decodes the DER public key from KMS and encodes its modulus (`n`) and exponent (`e`) as unpadded base64url for the JWKS. Terraform's `base64decode` requires UTF-8 input after decoding, so it cannot read DER directly.

It runs through `data.external` and needs `python3`, which both the provisioning image (`terraform/modules/platform-image/Dockerfile`) and the CI image (`ci/Containerfile`) provide.

## Inputs and outputs

| Input              | Description                                                             |
| ------------------ | ----------------------------------------------------------------------- |
| `regional_id`      | Regional cluster identifier used to name the resources                  |
| `signer_role_arns` | IAM roles permitted to sign login tokens; everything else is denied     |
| `force_destroy`    | Allow destroying a non-empty issuer bucket; ephemeral environments only |

| Output            | Description                                            |
| ----------------- | ------------------------------------------------------ |
| `issuer_url`      | HTTPS issuer URL advertised to hosted kube-apiservers  |
| `signing_key_arn` | KMS key ARN the Platform API signs with                |
| `signing_key_id`  | KMS key ID, published as the JWT `kid` and in the JWKS |
