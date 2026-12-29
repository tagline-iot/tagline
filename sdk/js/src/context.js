import { randomBytes } from "./random.js";

const ID = /^[a-z0-9][a-z0-9-]{0,62}$/;
const TOKEN = /^[\x21-\x7e]{1,128}$/;
const TRACEPARENT =
    /^(?!ff)[0-9a-f]{2}-(?!0{32})[0-9a-f]{32}-(?!0{16})[0-9a-f]{16}-[0-9a-f]{2}(?:-[\x21-\x7e]*)?$/;

export function validateId(value, name = "id") {
    if (typeof value !== "string" || !ID.test(value))
        throw new TypeError(`${name} must match ^[a-z0-9][a-z0-9-]{0,62}$`);
    return value;
}

export function validateToken(value, name = "token") {
    if (typeof value !== "string" || !TOKEN.test(value))
        throw new TypeError(`${name} must be 1 to 128 printable ASCII characters`);
    return value;
}

export function createRequestContext(apiKey, options = {}) {
    if (typeof apiKey !== "string" || apiKey.length === 0)
        throw new TypeError("apiKey must be a non-empty string");
    const requestId = options.requestId ?? randomHex();
    validateToken(requestId, "requestId");
    if (options.idempotencyKey != null) validateToken(options.idempotencyKey, "idempotencyKey");
    if (options.actingTenantId != null) validateId(options.actingTenantId, "actingTenantId");
    const { traceparent, tracestate } = options;
    if (
        traceparent != null &&
        (typeof traceparent !== "string" ||
            !TRACEPARENT.test(traceparent) ||
            (traceparent.startsWith("00-") && traceparent.length !== 55))
    )
        throw new TypeError("traceparent must be a valid W3C traceparent");
    if (
        tracestate != null &&
        (traceparent == null ||
            typeof tracestate !== "string" ||
            !/^[\x20-\x7e\t]{1,512}$/.test(tracestate))
    )
        throw new TypeError("tracestate requires traceparent and 1 to 512 printable characters");
    return Object.freeze({
        api_key: apiKey,
        request_id: requestId,
        idempotency_key: options.idempotencyKey ?? null,
        acting_tenant_id: options.actingTenantId ?? null,
        traceparent: traceparent ?? null,
        tracestate: tracestate ?? null,
    });
}

export function newIdempotencyKey() {
    return randomHex();
}
function randomHex() {
    return Array.from(randomBytes(16), (n) => n.toString(16).padStart(2, "0")).join("");
}
