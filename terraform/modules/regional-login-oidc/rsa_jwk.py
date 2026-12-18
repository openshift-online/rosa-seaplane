"""Convert a KMS DER SubjectPublicKeyInfo to RSA JWK parameters."""

import base64
import json
import sys

RSA_ENCRYPTION_OID = bytes.fromhex("06092a864886f70d010101")


def read_der(data, tag):
    """Return the value and remaining input for one DER element."""
    if len(data) < 2 or data[0] != tag:
        raise ValueError(f"expected DER tag {tag:#x}")

    length = data[1]
    offset = 2
    if length >= 128:
        length_size = length & 127
        offset += length_size
        if not length_size or len(data) < offset or data[2] == 0:
            raise ValueError("invalid DER length")
        length = int.from_bytes(data[2:offset], "big")
        if length < 128:
            raise ValueError("non-minimal DER length")

    end = offset + length
    if end > len(data):
        raise ValueError("truncated DER value")
    return data[offset:end], data[end:]


def unsigned_jwk_integer(value):
    if not value or value[0] & 0x80 or value == b"\x00":
        raise ValueError("expected a positive RSA parameter")
    if value[0] == 0:
        if not value[1] & 0x80:
            raise ValueError("non-minimal DER integer")
        value = value[1:]
    return base64.urlsafe_b64encode(value).decode("ascii").rstrip("=")


def rsa_jwk(public_key):
    spki, trailing = read_der(public_key, 0x30)
    algorithm, spki = read_der(spki, 0x30)
    if trailing or algorithm not in (RSA_ENCRYPTION_OID, RSA_ENCRYPTION_OID + b"\x05\x00"):
        raise ValueError("expected an RSA SubjectPublicKeyInfo")

    bits, trailing = read_der(spki, 0x03)
    if trailing or not bits or bits[0] != 0:
        raise ValueError("invalid RSA public key bit string")

    integers, trailing = read_der(bits[1:], 0x30)
    modulus, integers = read_der(integers, 0x02)
    exponent, integers = read_der(integers, 0x02)
    if trailing or integers:
        raise ValueError("unexpected data after RSA public key")
    return {"n": unsigned_jwk_integer(modulus), "e": unsigned_jwk_integer(exponent)}


def main():
    try:
        key = base64.b64decode(json.load(sys.stdin)["public_key"], validate=True)
        json.dump(rsa_jwk(key), sys.stdout)
    except (KeyError, TypeError, ValueError) as error:
        sys.exit(f"Cannot convert KMS RSA public key to JWK: {error}")


if __name__ == "__main__":
    main()
