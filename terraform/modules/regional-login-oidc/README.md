# regional-login-oidc

The OIDC issuer that hosted kube-apiservers validate AWS IAM login tokens against: a P-256 signing key in KMS, a private S3 bucket behind CloudFront, and the two static documents an issuer serves (`/.well-known/openid-configuration` and `/keys.json`).

See [AWS IAM Authentication for Hosted Clusters](../../../docs/design/aws-iam-hosted-cluster-authentication.md).

## Who can sign

The key policy lets account administrators manage the key but **denies `kms:Sign` to everyone except `signer_role_arns`**. The explicit deny is the control: with only the usual root statement, any sufficiently privileged principal in the account could mint cluster credentials.

## Why there is a Python script

`p256_coordinates.py` turns the DER public key KMS returns into the `x` and `y` coordinates a JWK needs. HCL cannot do it: there is no byte-slicing function, `base64decode` rejects non-UTF-8 input, and the 32-byte coordinate boundary does not fall on base64's 3-byte group boundary, so the encoded form cannot be split with `substr` either.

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
