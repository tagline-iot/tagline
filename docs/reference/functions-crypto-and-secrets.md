# tagline:crypto and tagline:secrets

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Grants](#grants)
- [tagline:secrets](#taglinesecrets)
- [Encodings](#encodings)
- [Random values, hashes and HMAC](#random-values-hashes-and-hmac)
- [Passwords](#passwords)
- [JSON Web Tokens](#json-web-tokens)

</details>
<!-- docs-nav:end -->

`tagline:crypto` gives functions random values, hashes, HMAC, password
hashing and JSON Web Tokens. `tagline:secrets` reads tenant secrets that an
administrator stored on the server. Together they let a function check who
is calling it; the [router's auth middleware](functions-http-router.md#authentication-and-authorization)
is built on them.

The primitives are native code ([functions/src/crypto.zig](../../functions/src/crypto.zig));
encodings and JWT handling are JavaScript ([functions/src/js/crypto.js](../../functions/src/js/crypto.js)).

## Grants

A function reaches secrets and key sets only when its manifest grants them:

```json
{"grants": {"secrets": ["jwt-key", "stripe.api_key"],
            "jwks": ["https://idp.example/.well-known/jwks.json"]}}
```

`tagline-fn deploy` writes these with `--secret <name>` and `--jwks <url>`,
both repeatable. Secret names are 1-64 characters of `A-Z a-z 0-9 _ - .`,
starting with a letter or digit. JWKS URLs must be `https`, or `http` on
`localhost`, `127.0.0.1` or `[::1]` for development. A function may hold at
most 32 secret grants and 8 JWKS grants.

## tagline:secrets

```js
import { secrets } from "tagline:secrets";

const key = await secrets.require("stripe.api_key");   // throws if not set
const flag = await secrets.get("feature-flag");        // null if not set
```

| Call | Returns |
|---|---|
| `secrets.get(name)` | The value (a string), or `null` when it is not set |
| `secrets.require(name)` | The value; throws an error with `code: "not-found"` when it is not set |

Reading a secret the manifest does not grant throws with
`code: "permission-denied"`. Under `tagline-fn run` without a server,
`--secret name=value` provides a value (and grants it unless `--manifest`
is given).

### Managing secrets

Administrators set secrets with the CLI or the API. No call returns a
value: only functions read them.

```sh
tagline-fn secret set acme jwt-key -                 # the value from standard input
tagline-fn secret set acme jwt-key --from-file key.txt
tagline-fn secret set acme jwks-url https://idp.example/.well-known/jwks.json
tagline-fn secret list acme                          # names and update times
tagline-fn secret delete acme jwt-key
```

With `-` or `--from-file`, one trailing newline is dropped, and the value
stays out of shell history. Values are UTF-8 text of at most 16 KiB;
base64-encode binary values.

| Method | Path | Body | Answers |
|---|---|---|---|
| `PUT` | `/api/secrets/:tenant/:name` | `{"value": "..."}` | 201 created, 200 replaced; creates the tenant if needed |
| `GET` | `/api/secrets/:tenant` | | `{"tenant", "secrets": [{"name", "createdAtMs", "updatedAtMs"}]}` |
| `DELETE` | `/api/secrets/:tenant/:name` | | 204, or 404 |

All three need the admin credentials. A changed secret takes effect at the
next invocation.

Secrets are stored in the control database as given, not encrypted. Protect
that file, and its backups, as you would the secrets themselves.

## Encodings

Binary values are `Uint8Array`. Functions that take data accept a string
(encoded as UTF-8), a `Uint8Array` or an `ArrayBuffer`, of at most 4 MiB.

| Export | Does |
|---|---|
| `toBase64(bytes)`, `fromBase64(text)` | Standard base64; `fromBase64` also reads URL-safe and unpadded input |
| `toBase64Url(bytes)`, `fromBase64Url(text)` | URL-safe base64 without padding |
| `toHex(bytes)`, `fromHex(text)` | Lowercase hex |
| `utf8Encode(text)`, `utf8Decode(bytes)` | Between strings and UTF-8 bytes |

## Random values, hashes and HMAC

Functions that return bytes take an optional last argument, `"hex"`,
`"base64"` or `"base64url"`, to return a string instead.

| Export | Does |
|---|---|
| `randomBytes(n, encoding?)` | `n` (at most 65536) cryptographically secure random bytes |
| `randomUUID()` | A random version 4 UUID |
| `randomToken(bytes = 32)` | A random base64url string, for session IDs and API keys |
| `digest(algorithm, data, encoding?)` | `sha1`, `sha256`, `sha384` or `sha512`; `hash` is the same function |
| `hmac(algorithm, key, data, encoding?)` | HMAC with one of the same hashes |
| `timingSafeEqual(a, b)` | Compares in time that does not depend on where the inputs differ; use it for signatures and API keys |

```js
import { hmac, timingSafeEqual } from "tagline:crypto";

// A webhook signed with a shared secret, such as GitHub's X-Hub-Signature-256.
const expected = "sha256=" + hmac("sha256", await secrets.require("webhook-secret"), req.rawBody, "hex");
if (!timingSafeEqual(expected, req.get("x-hub-signature-256") ?? "")) throw new HttpError(401, "bad signature");
```

## Passwords

```js
import { hashPassword, verifyPassword } from "tagline:crypto";

const stored = await hashPassword(password);         // "$argon2id$v=19$m=19456,t=2,p=1$..."
const ok = await verifyPassword(attempt, stored);    // true or false
```

Hashes are Argon2id with the OWASP parameters (19 MiB, 2 passes), as a PHC
string to store as is. `verifyPassword` refuses hashes that would cost more
than 256 MiB, 16 passes or 4 lanes, so a stored hash cannot be used to tie
up the server. Hashing takes about 30 ms in a release build. That time does
not count against the function's CPU budget, but it does count against its
wall-clock timeout.
Invocation records show the time spent hashing as `passwords` in their
[host-call timings](functions-observability.md#host-call-timings).

## JSON Web Tokens

```js
import { jwt } from "tagline:crypto";

const claims = await jwt.verify(token, {
    jwksUri: "https://idp.example/.well-known/jwks.json",   // granted with --jwks
    algorithms: ["RS256"],
    issuer: "https://idp.example/",
    audience: "my-api",
});
```

### jwt.verify(token, options)

Returns the claims, or throws a `JwtError` whose `code` says why. The key
comes from exactly one of three places, and the kind of key decides which
algorithms can be accepted:

| Option | Key | Algorithms |
|---|---|---|
| `secret` | A shared secret, string or bytes | `HS256`, `HS384`, `HS512` |
| `key` | A public JWK, or a key set `{keys: [...]}` | `RS*`, `PS*`, `ES256`, `ES384`, `EdDSA` |
| `jwksUri` | A JSON Web Key Set fetched by the server | the same as `key` |

A secret is never used for an asymmetric token, and a public key never for
an HMAC token, so a public key cannot be passed off as an HMAC secret to
forge tokens. `alg: "none"` is always refused.

| Option | Default | Checks |
|---|---|---|
| `algorithms` | `["HS256"]` with `secret`, else `["RS256"]` | The token's `alg` must be one of these |
| `issuer` | | `iss` equals it (or one of a list) |
| `audience` | | `aud`, or one of the values in `aud`, equals it (or one of a list) |
| `subject` | | `sub` equals it |
| `clockTolerance` | 30 | Seconds of clock skew allowed for `exp`, `nbf` and `maxAge` |
| `maxAge` | | Seconds since `iat` |
| `requireExpiration` | `true` | The token must have `exp` |
| `requiredClaims` | | Claim names that must be present |
| `complete` | `false` | Return `{header, payload}` instead of the claims |
| `now` | `Date.now()` | Milliseconds, for tests |

With a key set, the key is chosen by the token's `kid` and by `kty`, `use`
and `alg` when the key states them.

| `code` | Meaning |
|---|---|
| `malformed` | Not three base64url parts of JSON, or a claim of the wrong type, or `exp`/`iat`/a required claim is missing |
| `algorithm-not-allowed` | `alg` is `none`, or not in `algorithms` |
| `key-not-found` | No key matches the token, or no key option suits the algorithm |
| `invalid-signature` | The signature does not match |
| `expired`, `not-yet-valid` | `exp`, `maxAge` or `nbf` |
| `issuer-mismatch`, `audience-mismatch`, `subject-mismatch` | The claim is not accepted |
| `key-set-invalid` | The JWKS is not a JSON object with a `keys` array |

Fetching a JWKS that is not granted throws with `code: "permission-denied"`,
and one the server cannot fetch throws with `code: "unavailable"`.

### Key sets from an identity provider

Auth0, Okta, Keycloak, Cognito, Entra ID and Google all publish their
signing keys as a JWKS. The function cannot reach the network, so the
server fetches the key set for it and caches it for every function:

- A key set is reused for 10 minutes.
- When a token names a `kid` the cached copy lacks, because the provider
  has rotated its keys, the server refetches. It does this at most once a
  minute per URL, so tokens with made-up key IDs cannot make it flood the
  provider. Providers publish a new key before they sign with it, so this
  delay matters only for a provider that does not.
- When a refetch fails, the server serves the stale copy. With no copy at
  all, it waits 10 seconds before trying again, so an outage fails fast.
- A fetch takes at most 5 seconds and 256 KiB, and follows at most 3
  redirects.

Under `tagline-fn run`, `--jwks <url>` grants the URL and fetches it for
real.

### jwt.sign(claims, key, options)

```js
const token = await jwt.sign({ sub: "svc-billing" }, await secrets.require("service-key"), { expiresIn: 300 });
```

`key` is a secret for `HS256`/`HS384`/`HS512` (the default is `HS256`), or a
private JWK with `d` for `ES256`, `ES384` or `EdDSA`. Signing with RSA is
not supported. `iat` is set to now.

| Option | Sets |
|---|---|
| `algorithm` | `alg`; by default `HS256`, or the JWK's `alg` or curve |
| `expiresIn`, `notBefore` | `exp` and `nbf`, in seconds from now |
| `issuer`, `audience`, `subject` | `iss`, `aud`, `sub` |
| `keyId` | `kid`; by default the JWK's `kid` |
| `header` | Extra header fields |

`jwt.decode(token)` returns `{header, payload}` without checking anything.
Never trust what it returns.
