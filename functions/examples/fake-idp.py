#!/usr/bin/env python3
"""A stand-in identity provider for trying functions/examples/auth.js locally.

It signs RS256 tokens with an RSA key it creates once (with the openssl
command) and serves the public key as a JSON Web Key Set, as Auth0, Okta,
Keycloak, Cognito or Entra ID do. Only for testing: anyone who can run it
can mint tokens.

    functions/examples/fake-idp.py serve                # JWKS on http://127.0.0.1:8000/.well-known/jwks.json
    functions/examples/fake-idp.py token --sub ada --scope "read:notes write:notes" --role admin
    functions/examples/fake-idp.py rotate               # a new key: tokens show a new kid

Tokens have issuer http://127.0.0.1:8000/ and audience notes-api unless
--issuer/--audience say otherwise, and expire after --ttl seconds (3600).
"""

import argparse
import base64
import hashlib
import http.server
import json
import os
import pathlib
import subprocess
import sys
import time

STATE = pathlib.Path(os.environ.get("XDG_CACHE_HOME", pathlib.Path.home() / ".cache")) / "tagline-fake-idp"
KEY = STATE / "key.pem"
DEFAULT_ISSUER = "http://127.0.0.1:8000/"
DEFAULT_AUDIENCE = "notes-api"


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def ensure_key(rotate: bool = False) -> None:
    STATE.mkdir(parents=True, exist_ok=True)
    if rotate or not KEY.exists():
        subprocess.run(["openssl", "genrsa", "-out", str(KEY), "2048"], check=True, capture_output=True)
        KEY.chmod(0o600)


def public_jwk() -> dict:
    ensure_key()
    modulus = subprocess.run(["openssl", "rsa", "-in", str(KEY), "-noout", "-modulus"], check=True, capture_output=True, text=True)
    n = bytes.fromhex(modulus.stdout.strip().split("=", 1)[1])
    # The key ID is a hash of the modulus, so it changes when the key rotates.
    kid = b64url(hashlib.sha256(n).digest()[:12])
    return {"kty": "RSA", "use": "sig", "alg": "RS256", "kid": kid, "n": b64url(n), "e": "AQAB"}


def sign(claims: dict) -> str:
    header = {"alg": "RS256", "typ": "JWT", "kid": public_jwk()["kid"]}
    signing_input = b64url(json.dumps(header, separators=(",", ":")).encode()) + "." + b64url(json.dumps(claims, separators=(",", ":")).encode())
    signature = subprocess.run(["openssl", "dgst", "-sha256", "-sign", str(KEY)], input=signing_input.encode(), check=True, capture_output=True).stdout
    return signing_input + "." + b64url(signature)


def serve(host: str, port: int) -> None:
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path not in ("/.well-known/jwks.json", "/jwks.json"):
                self.send_error(404)
                return
            body = json.dumps({"keys": [public_jwk()]}).encode()
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = http.server.ThreadingHTTPServer((host, port), Handler)
    print(f"JWKS at http://{host}:{port}/.well-known/jwks.json (key {public_jwk()['kid']})", file=sys.stderr)
    server.serve_forever()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    serve_parser = commands.add_parser("serve", help="serve the JWKS")
    serve_parser.add_argument("--host", default="127.0.0.1")
    serve_parser.add_argument("--port", type=int, default=8000)
    token = commands.add_parser("token", help="print a signed token")
    token.add_argument("--sub", default="ada")
    token.add_argument("--scope", default="read:notes", help="space-separated scopes")
    token.add_argument("--role", action="append", default=[], help="repeatable")
    token.add_argument("--issuer", default=DEFAULT_ISSUER)
    token.add_argument("--audience", default=DEFAULT_AUDIENCE)
    token.add_argument("--ttl", type=int, default=3600, help="seconds; negative for an expired token")
    commands.add_parser("rotate", help="replace the signing key")
    args = parser.parse_args()

    if args.command == "serve":
        serve(args.host, args.port)
    elif args.command == "rotate":
        ensure_key(rotate=True)
        print(f"new key {public_jwk()['kid']}", file=sys.stderr)
    else:
        now = int(time.time())
        claims = {"iss": args.issuer, "aud": args.audience, "sub": args.sub, "scope": args.scope, "roles": args.role, "iat": now, "exp": now + args.ttl}
        print(sign(claims))


if __name__ == "__main__":
    main()
