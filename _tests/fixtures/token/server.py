#!/usr/bin/env python3
"""Self-contained OAuth2 token server for the e2e bearer-registry fixture.

Docker Registry v2 token auth: the registry answers a WWW-Authenticate
challenge pointing here; clients present Basic credentials plus a scope,
and receive an RS256-signed JWT. The registry verifies the signature
against its ROOTCERTBUNDLE (the self-signed certificate's public key).

Everything is pure python + the key pair mounted in: no openssl, no
crypto package. RSA signing uses python's pow() over the PKCS#1 v1.5
encoding of a SHA-256 digest; the JWK header embeds the certificate
chain (x5c) and the public modulus/exponent so the registry can verify.

One user (TOKEN_USER/TOKEN_PASS env). The requested scope is granted as
long as the credentials match; the registry enforces it, not this server.
"""
import base64
import hashlib
import hmac
import json
import os
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

USER = os.environ.get("TOKEN_USER", "e2e-user")
PASS = os.environ.get("TOKEN_PASS", "e2e-pass")
ISSUER = os.environ.get("TOKEN_ISSUER", "e2e-token-service")
SERVICE = os.environ.get("TOKEN_SERVICE", "token-service")
KEY_PEM = os.environ.get("TOKEN_KEY", "/tmp/e2e-token.key")
CERT_PEM = os.environ.get("TOKEN_CERT", "")
PORT = int(os.environ.get("TOKEN_PORT", "5556"))

# ---------------------------------------------------------------------------
# ASN.1 DER: a minimal cursor, just enough for RSA keys
# ---------------------------------------------------------------------------


class DER:
    def __init__(self, data, pos=0):
        self.d, self.p = data, pos

    def _len(self):
        n = self.d[self.p]
        self.p += 1
        if n & 0x80:
            k = n & 0x7F
            n = int.from_bytes(self.d[self.p:self.p + k], "big")
            self.p += k
        return n

    def seq(self):
        assert self.d[self.p] == 0x30, f"expected SEQ at {self.p}"
        self.p += 1
        length = self._len()
        return DER(self.d, self.p), self.p + length

    def integer(self):
        assert self.d[self.p] == 0x02, f"expected INT at {self.p}"
        self.p += 1
        length = self._len()
        v = int.from_bytes(self.d[self.p:self.p + length], "big")
        self.p += length
        return v

    def skip(self):
        self.p += 1
        length = self._len()
        blob = self.d[self.p:self.p + length]
        self.p += length
        return blob


def pem_body(path: str) -> bytes:
    lines = open(path).read().strip().splitlines()
    body = "".join(line for line in lines if not line.startswith("-----"))
    return base64.b64decode(body)


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def b64u_int(x: int) -> str:
    return b64url(x.to_bytes((x.bit_length() + 7) // 8, "big"))


# ---------------------------------------------------------------------------
# RSA signing (RS256): PKCS#1 v1.5 over SHA-256, pure python
# ---------------------------------------------------------------------------

# DER-encoded DigestInfo prefix for SHA-256 (RFC 8017 section 9.2).
SHA256_PREFIX = bytes.fromhex("3031300d060960864801650304020105000420")


def rs256_sign(data: bytes, n: int, d: int) -> bytes:
    k = (n.bit_length() + 7) // 8
    digest = hashlib.sha256(data).digest()
    t = SHA256_PREFIX + digest
    em = b"\x00\x01" + b"\xff" * (k - len(t) - 3) + b"\x00" + t
    sig = pow(int.from_bytes(em, "big"), d, n)
    return sig.to_bytes(k, "big")


class RSAKey:
    """An RSA key pair read from a PEM private key (PKCS#8 PrivateKeyInfo)."""

    def __init__(self, pem_path: str):
        der = pem_body(pem_path)
        info, _ = DER(der).seq()         # PrivateKeyInfo
        info.integer()                   # version
        info.skip()                      # algorithm AlgorithmIdentifier
        key_der = info.skip()            # privateKey OCTET STRING
        key, _ = DER(key_der).seq()      # RSAPrivateKey
        self.version = key.integer()     # version (0)
        self.n = key.integer()           # modulus
        self.e = key.integer()           # public exponent
        self.d = key.integer()           # private exponent
        self.bits = self.n.bit_length()

    def sign(self, data: bytes) -> bytes:
        return rs256_sign(data, self.n, self.d)

    def jwk(self, cert_path: str) -> dict:
        jwk = {"kty": "RSA", "n": b64u_int(self.n), "e": b64u_int(self.e)}
        if cert_path:
            jwk["x5c"] = [base64.b64encode(pem_body(cert_path)).decode()]
        return jwk


RSA = None


def key() -> RSAKey:
    global RSA
    if RSA is None:
        RSA = RSAKey(KEY_PEM)
    return RSA


# ---------------------------------------------------------------------------
# JWT minting
# ---------------------------------------------------------------------------


def parse_scope(scope: str):
    for entry in scope.split() if scope else []:
        parts = entry.split(":")
        if len(parts) >= 3 and parts[0] == "repository":
            yield parts[1], parts[2].split(",")


def make_token(subject: str, scope: str) -> str:
    header = b64url(json.dumps({
        "alg": "RS256", "typ": "JWT",
        "jwk": key().jwk(CERT_PEM),
    }).encode())
    now = int(time.time())
    payload = b64url(json.dumps({
        "iss": ISSUER, "sub": subject, "aud": SERVICE,
        "exp": now + 3600, "nbf": now - 10, "iat": now,
        "access": [{"type": "repository", "name": n, "actions": a}
                    for n, a in parse_scope(scope)],
    }).encode())
    signing_input = f"{header}.{payload}".encode()
    sig = b64url(key().sign(signing_input))
    return f"{header}.{payload}.{sig}"


def check_basic_auth(header: str) -> str:
    if not header or not header.startswith("Basic "):
        return ""
    try:
        user, _, password = base64.b64decode(header[6:]).decode().partition(":")
    except Exception:
        return ""
    if hmac.compare_digest(user, USER) and hmac.compare_digest(password, PASS):
        return user
    return ""


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if urlparse(self.path).path != "/token":
            self.send_error(404)
            return
        user = check_basic_auth(self.headers.get("Authorization", ""))
        if not user:
            self.send_response(401)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"errors":[{"code":"UNAUTHORIZED"}]}')
            return
        q = parse_qs(urlparse(self.path).query)
        token = make_token(user, q.get("scope", [""])[0])
        body = json.dumps({"token": token, "access_token": token,
                           "expires_in": 3600,
                           "issued_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    HTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
