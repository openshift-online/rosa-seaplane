"""Split a KMS P-256 public key into the JWK coordinates the JWKS needs.

KMS returns the public key as base64-encoded DER (SubjectPublicKeyInfo). A JWK
needs the two 32-byte curve coordinates, base64url encoded without padding.

Terraform cannot do this itself: it has no byte slicing, `base64decode` rejects
non-UTF-8 input, and the 32-byte coordinate boundary does not fall on base64's
3-byte group boundary, so the encoded form cannot be split with `substr` either.

Reads `{"public_key": "<base64 DER>"}` on stdin, writes `{"x": ..., "y": ...}`.
See README.md.
"""

import base64
import json
import sys

# SubjectPublicKeyInfo header for id-ecPublicKey / prime256v1 / uncompressed
# point. Everything after it is the two coordinates, 32 bytes each.
PREFIX = bytes.fromhex("3059301306072a8648ce3d020106082a8648ce3d03010703420004")


def b64url(coordinate):
    return base64.urlsafe_b64encode(coordinate).decode("ascii").rstrip("=")


def main():
    key = base64.b64decode(json.load(sys.stdin)["public_key"], validate=True)
    if not key.startswith(PREFIX) or len(key) != len(PREFIX) + 64:
        sys.exit("expected an uncompressed P-256 public key in DER SubjectPublicKeyInfo form")
    json.dump({"x": b64url(key[-64:-32]), "y": b64url(key[-32:])}, sys.stdout)


if __name__ == "__main__":
    main()
