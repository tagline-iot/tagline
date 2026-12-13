// tagline:crypto: random values, hashes, HMAC, passwords and JSON Web Tokens.
//
//   import { randomUUID, hashPassword, verifyPassword, jwt } from "tagline:crypto";
//
//   const claims = await jwt.verify(token, {
//       jwksUri: "https://idp.example/.well-known/jwks.json",   // granted in the manifest
//       algorithms: ["RS256"], issuer: "https://idp.example/", audience: "my-api",
//   });
//
// Binary values are Uint8Array. Inputs may be strings (UTF-8), Uint8Array
// or ArrayBuffer. The primitives are native (crypto.zig); this module adds
// encodings and JWT handling on top.

import { core } from "tagline:crypto/core";

// --- encodings -------------------------------------------------------------------

const B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const B64_LOOKUP = new Map([...B64].map((char, index) => [char, index]));
B64_LOOKUP.set("-", 62).set("_", 63);

export function toBase64(bytes) {
    if (typeof bytes === "string") bytes = utf8Encode(bytes);
    let out = "";
    for (let i = 0; i < bytes.length; i += 3) {
        const n = (bytes[i] << 16) | ((bytes[i + 1] ?? 0) << 8) | (bytes[i + 2] ?? 0);
        out += B64[(n >> 18) & 63] + B64[(n >> 12) & 63];
        out += i + 1 < bytes.length ? B64[(n >> 6) & 63] : "=";
        out += i + 2 < bytes.length ? B64[n & 63] : "=";
    }
    return out;
}

export function toBase64Url(bytes) {
    return toBase64(bytes).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

/** Standard or URL-safe base64, with or without padding. */
export function fromBase64(text) {
    const clean = text.replace(/[=\s]/g, "");
    const out = new Uint8Array(Math.floor((clean.length * 3) / 4));
    let buffer = 0, bits = 0, length = 0;
    for (const char of clean) {
        const value = B64_LOOKUP.get(char);
        if (value === undefined) throw new TypeError("invalid base64");
        buffer = ((buffer << 6) | value) & 0xffffff;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out[length++] = (buffer >> bits) & 255;
        }
    }
    return out.subarray(0, length);
}

export const fromBase64Url = fromBase64;

export function toHex(bytes) {
    let out = "";
    for (const byte of bytes) out += byte.toString(16).padStart(2, "0");
    return out;
}

export function fromHex(text) {
    if (text.length % 2 !== 0 || /[^0-9a-f]/i.test(text)) throw new TypeError("invalid hex");
    const out = new Uint8Array(text.length / 2);
    for (let i = 0; i < out.length; i += 1) out[i] = parseInt(text.slice(i * 2, i * 2 + 2), 16);
    return out;
}

export function utf8Encode(text) {
    const bytes = [];
    for (const char of text) {
        const code = char.codePointAt(0);
        if (code < 0x80) bytes.push(code);
        else if (code < 0x800) bytes.push(0xc0 | (code >> 6), 0x80 | (code & 63));
        else if (code < 0x10000) bytes.push(0xe0 | (code >> 12), 0x80 | ((code >> 6) & 63), 0x80 | (code & 63));
        else bytes.push(0xf0 | (code >> 18), 0x80 | ((code >> 12) & 63), 0x80 | ((code >> 6) & 63), 0x80 | (code & 63));
    }
    return Uint8Array.from(bytes);
}

export function utf8Decode(bytes) {
    let out = "";
    for (let i = 0; i < bytes.length; ) {
        const byte = bytes[i];
        let code, extra;
        if (byte < 0x80) [code, extra] = [byte, 0];
        else if (byte >= 0xf0) [code, extra] = [byte & 7, 3];
        else if (byte >= 0xe0) [code, extra] = [byte & 15, 2];
        else if (byte >= 0xc0) [code, extra] = [byte & 31, 1];
        else throw new TypeError("invalid UTF-8");
        for (let j = 1; j <= extra; j += 1) {
            const next = bytes[i + j];
            if (next === undefined || (next & 0xc0) !== 0x80) throw new TypeError("invalid UTF-8");
            code = (code << 6) | (next & 63);
        }
        out += String.fromCodePoint(code);
        i += extra + 1;
    }
    return out;
}

function encode(bytes, encoding) {
    switch (encoding) {
        case undefined:
        case null:
            return bytes;
        case "hex":
            return toHex(bytes);
        case "base64":
            return toBase64(bytes);
        case "base64url":
            return toBase64Url(bytes);
        default:
            throw new TypeError(`unknown encoding ${encoding}; use hex, base64 or base64url`);
    }
}

// --- primitives ------------------------------------------------------------------

/** `n` cryptographically secure random bytes. */
export function randomBytes(n, encoding) {
    return encode(core.randomBytes(n), encoding);
}

/** A random (version 4) UUID. */
export function randomUUID() {
    const bytes = core.randomBytes(16);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = toHex(bytes);
    return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

/** A random token for sessions or API keys: 32 bytes, base64url. */
export function randomToken(bytes = 32) {
    return toBase64Url(core.randomBytes(bytes));
}

/** `digest("sha256", data, "hex")`: sha1, sha256, sha384 or sha512. */
export function digest(algorithm, data, encoding) {
    return encode(core.digest(algorithm, data), encoding);
}

export const hash = digest;

/** `hmac("sha256", key, data, "hex")`, e.g. to check a webhook signature. */
export function hmac(algorithm, key, data, encoding) {
    return encode(core.hmac(algorithm, key, data), encoding);
}

/** Compare secrets in constant time. */
export function timingSafeEqual(a, b) {
    return core.timingSafeEqual(a, b);
}

/** An Argon2id hash (PHC string) to store instead of the password. */
export async function hashPassword(password) {
    return core.hashPassword(password);
}

export async function verifyPassword(password, hash) {
    return core.verifyPassword(password, hash);
}

// --- JSON Web Tokens ------------------------------------------------------------

export class JwtError extends Error {
    constructor(code, message) {
        super(message);
        this.name = "JwtError";
        this.code = code;
    }
}

const HMAC_ALGORITHMS = { HS256: "sha256", HS384: "sha384", HS512: "sha512" };
const KEY_TYPES = { RS: "RSA", PS: "RSA", ES: "EC", Ed: "OKP" };

function keyTypeFor(algorithm) {
    return KEY_TYPES[algorithm.slice(0, 2)];
}

function decodeSegment(segment, what) {
    try {
        return JSON.parse(utf8Decode(fromBase64Url(segment)));
    } catch {
        throw new JwtError("malformed", `the token's ${what} is not base64url JSON`);
    }
}

/** Split a token without checking it. Never trust the result. */
function decode(token) {
    if (typeof token !== "string") throw new JwtError("malformed", "the token must be a string");
    const parts = token.split(".");
    if (parts.length !== 3) throw new JwtError("malformed", "a JWT has three parts");
    const header = decodeSegment(parts[0], "header");
    const payload = decodeSegment(parts[1], "payload");
    if (typeof header !== "object" || header === null || typeof payload !== "object" || payload === null) {
        throw new JwtError("malformed", "the token's header and payload must be objects");
    }
    return { header, payload, signingInput: `${parts[0]}.${parts[1]}`, signature: parts[2] };
}

// JWKS documents fetched during this invocation.
const keySets = new Map();

async function keySet(uri, refresh) {
    if (!refresh && keySets.has(uri)) return keySets.get(uri);
    let parsed;
    try {
        parsed = JSON.parse(core.keySet(uri, refresh));
    } catch (err) {
        if (err.code) throw err;
        throw new JwtError("key-set-invalid", "the JWKS is not JSON");
    }
    if (!Array.isArray(parsed?.keys)) throw new JwtError("key-set-invalid", "the JWKS has no keys");
    keySets.set(uri, parsed);
    return parsed;
}

function candidates(keys, header) {
    const kty = keyTypeFor(header.alg);
    return keys.filter((key) =>
        key && key.kty === kty && (key.use === undefined || key.use === "sig") &&
        (key.alg === undefined || key.alg === header.alg) &&
        (header.kid === undefined || key.kid === header.kid));
}

function asList(value) {
    return value === undefined ? [] : Array.isArray(value) ? value : [value];
}

function checkClaims(payload, options) {
    const now = Math.floor((options.now ?? Date.now()) / 1000);
    const tolerance = options.clockTolerance ?? 30;
    const number = (name) => {
        if (payload[name] !== undefined && typeof payload[name] !== "number") throw new JwtError("malformed", `the ${name} claim must be a number`);
        return payload[name];
    };
    const exp = number("exp"), nbf = number("nbf"), iat = number("iat");
    if (exp !== undefined && now > exp + tolerance) throw new JwtError("expired", "the token has expired");
    if (exp === undefined && options.requireExpiration !== false) throw new JwtError("malformed", "the token has no exp claim");
    if (nbf !== undefined && now + tolerance < nbf) throw new JwtError("not-yet-valid", "the token is not valid yet");
    if (options.maxAge !== undefined) {
        if (iat === undefined) throw new JwtError("malformed", "the token has no iat claim");
        if (now - tolerance > iat + options.maxAge) throw new JwtError("expired", "the token is too old");
    }
    if (options.issuer !== undefined && !asList(options.issuer).includes(payload.iss)) {
        throw new JwtError("issuer-mismatch", "the token's issuer is not accepted");
    }
    if (options.audience !== undefined) {
        const audiences = asList(payload.aud);
        if (!asList(options.audience).some((wanted) => audiences.includes(wanted))) {
            throw new JwtError("audience-mismatch", "the token is not for this audience");
        }
    }
    if (options.subject !== undefined && payload.sub !== options.subject) throw new JwtError("subject-mismatch", "the token's subject is not accepted");
    for (const claim of options.requiredClaims ?? []) {
        if (payload[claim] === undefined) throw new JwtError("malformed", `the token has no ${claim} claim`);
    }
}

/**
 * Verify a JWT and return its claims. Options:
 * - `secret` (HS256/384/512), or `key` (a JWK or `{keys: [...]}`), or
 *   `jwksUri` (granted with --jwks; keys are cached by the server);
 * - `algorithms`: accepted algorithms (default `["HS256"]` with `secret`,
 *   otherwise `["RS256"]`); the token's `alg` must be one of them;
 * - `issuer`, `audience` (a value or a list), `subject`;
 * - `clockTolerance` (seconds, default 30), `maxAge` (seconds since `iat`),
 *   `requireExpiration` (default true), `requiredClaims`, `complete`
 *   (return `{header, payload}`).
 */
async function verify(token, options = {}) {
    const { header, payload, signingInput, signature } = decode(token);
    const algorithms = options.algorithms ?? (options.secret !== undefined ? ["HS256"] : ["RS256"]);
    if (typeof header.alg !== "string" || header.alg === "none" || !algorithms.includes(header.alg)) {
        throw new JwtError("algorithm-not-allowed", `algorithm ${header.alg} is not accepted`);
    }
    let signatureBytes;
    try {
        signatureBytes = fromBase64Url(signature);
    } catch {
        throw new JwtError("malformed", "the signature is not base64url");
    }

    if (HMAC_ALGORITHMS[header.alg]) {
        // A secret is only ever used for HMAC: a public key passed as a
        // secret cannot be abused to forge HS256 tokens.
        if (options.secret === undefined) throw new JwtError("key-not-found", "HMAC tokens need options.secret");
        const expected = core.hmac(HMAC_ALGORITHMS[header.alg], options.secret, signingInput);
        if (!core.timingSafeEqual(expected, signatureBytes)) throw new JwtError("invalid-signature", "the signature does not match");
    } else {
        let keys;
        if (options.key !== undefined) keys = options.key.keys ?? [options.key];
        else if (options.jwksUri !== undefined) keys = (await keySet(options.jwksUri, false)).keys;
        else throw new JwtError("key-not-found", "asymmetric tokens need options.key or options.jwksUri");
        let found = candidates(keys, header);
        if (found.length === 0 && options.jwksUri !== undefined && header.kid !== undefined) {
            // The provider may have rotated its keys since the cached copy.
            found = candidates((await keySet(options.jwksUri, true)).keys, header);
        }
        if (found.length === 0) throw new JwtError("key-not-found", `no key ${header.kid ?? ""} for ${header.alg}`.replace("  ", " "));
        const valid = found.some((key) => core.verify(header.alg, JSON.stringify(key), signingInput, signatureBytes));
        if (!valid) throw new JwtError("invalid-signature", "the signature does not match");
    }

    checkClaims(payload, options);
    return options.complete ? { header, payload } : payload;
}

/**
 * Sign claims into a JWT. `key` is a secret (string or bytes) for HS256/384/512,
 * or a private JWK (with `d`) for ES256, ES384 or EdDSA. Options:
 * `algorithm` (default HS256, or the JWK's alg), `expiresIn` (seconds),
 * `notBefore` (seconds from now), `issuer`, `audience`, `subject`, `keyId`,
 * `header` (extra header fields). `iat` is set to now.
 */
async function sign(claims, key, options = {}) {
    const algorithm = options.algorithm ?? (typeof key === "object" && !(key instanceof Uint8Array) ? key.alg ?? (key.kty === "OKP" ? "EdDSA" : key.crv === "P-384" ? "ES384" : "ES256") : "HS256");
    const now = Math.floor(Date.now() / 1000);
    const payload = { iat: now, ...claims };
    if (options.expiresIn !== undefined) payload.exp = now + options.expiresIn;
    if (options.notBefore !== undefined) payload.nbf = now + options.notBefore;
    if (options.issuer !== undefined) payload.iss = options.issuer;
    if (options.audience !== undefined) payload.aud = options.audience;
    if (options.subject !== undefined) payload.sub = options.subject;
    const header = { alg: algorithm, typ: "JWT", ...options.header };
    const kid = options.keyId ?? (typeof key === "object" ? key.kid : undefined);
    if (kid !== undefined) header.kid = kid;
    const signingInput = `${toBase64Url(JSON.stringify(header))}.${toBase64Url(JSON.stringify(payload))}`;
    let signature;
    if (HMAC_ALGORITHMS[algorithm]) {
        if (typeof key !== "string" && !(key instanceof Uint8Array)) throw new JwtError("invalid-key", `${algorithm} needs a secret string or bytes`);
        signature = core.hmac(HMAC_ALGORITHMS[algorithm], key, signingInput);
    } else {
        signature = core.sign(algorithm, JSON.stringify(key), signingInput);
    }
    return `${signingInput}.${toBase64Url(signature)}`;
}

export const jwt = Object.freeze({
    sign,
    verify,
    /** The header and payload, unverified. */
    decode: (token) => {
        const { header, payload } = decode(token);
        return { header, payload };
    },
});
