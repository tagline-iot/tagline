import { payloadBytes, valueList } from "./payload.js";

/** Iterate only application uplinks from the tenant's LNS event cursor. */
export async function* tailUplinks(client, options = {}) {
    if (!client?.events || typeof client.events.tail !== "function")
        throw new TypeError("an LNS Client is required");
    for await (const event of client.events.tail(options)) {
        if (!isUplinkEvent(event)) continue;
        yield { event, uplink: event.uplink };
    }
}

export function isUplinkEvent(event) {
    const type = event?.event_type ?? event?.eventType;
    return type === "APPLICATION_UPLINK" || type === "application.uplink" || type === 1;
}

/**
 * Project schema-decoded uplink leaves into chart metrics.
 * `mapping` maps public metric names to canonical schema paths. A path array
 * provides ordered aliases, for example `{ temperature: ['temp', 'temperature'] }`.
 */
export function metricPoint(event, mapping = {}) {
    if (!isUplinkEvent(event)) throw new TypeError("event must be an application uplink");
    const uplink = event.uplink;
    const decoded = uplink?.payload_decode ?? uplink?.payloadDecode;
    const values = decoded && ["DECODED", 1].includes(decoded.status) ? (decoded.values ?? []) : [];
    const byPath = new Map(values.map((value) => [value.path, value]));
    const payload = uplink?.payload == null ? null : payloadBytes(uplink.payload);
    const metrics = {};
    for (const [name, configured] of Object.entries(mapping)) {
        const config =
            typeof configured === "string" || Array.isArray(configured)
                ? { paths: Array.isArray(configured) ? configured : [configured] }
                : configured;
        const paths = config.paths ?? (config.path ? [config.path] : []);
        const leaf = paths.map((path) => byPath.get(path)).find(Boolean);
        let value = leaf?.normalized_value ?? leaf?.integer_value ?? leaf?.boolean_value;
        let unit = leaf?.unit ?? config.unit;
        if (
            value === undefined &&
            payload &&
            Number.isInteger(config.offset) &&
            Number.isInteger(config.width) &&
            config.offset >= 0 &&
            config.width > 0 &&
            config.width <= 6 &&
            config.offset + config.width <= payload.length
        ) {
            value = 0;
            for (let index = 0; index < config.width; index++)
                value = value * 256 + payload[config.offset + index];
            if (config.signed && value >= 2 ** (config.width * 8 - 1))
                value -= 2 ** (config.width * 8);
            value *= config.scale ?? 1;
        }
        if (typeof value !== "number" && typeof value !== "boolean") continue;
        metrics[name] = {
            value,
            ...(unit ? { unit } : {}),
            ...(paths[0] ? { path: paths[0] } : {}),
        };
    }
    if (Object.keys(metrics).length === 0) return null;
    return {
        eventId: event.event_id ?? event.eventId,
        deviceEui: event.dev_eui ?? event.devEui,
        receivedAtMs: uplink.received_at ?? uplink.receivedAt,
        metrics,
    };
}

/**
 * Tail uplinks and publish chart points through the function stream hub.
 * `publish` is the `publish` export from `tagline:events`.
 */
export async function streamUplinks(
    client,
    { channel, publish, mapping = {}, ...tailOptions } = {},
) {
    if (typeof publish !== "function")
        throw new TypeError("publish from tagline:events is required");
    if (typeof channel !== "string" || !/^[a-z0-9][a-z0-9._-]{0,63}$/.test(channel))
        throw new TypeError("channel must be a stream channel name");
    for await (const { event } of tailUplinks(client, tailOptions)) {
        const point = metricPoint(event, mapping);
        if (point) await publish(`stream:${channel}`, "point", point);
    }
}

/**
 * Schema-directed helpers for raw uplink decode and typed downlink encoding.
 * `encode` takes an object of fields, or the API's list of values.
 */
export function payloadCodec(client) {
    if (!client?.schemas || typeof client.schemas.call !== "function")
        throw new TypeError("an LNS Client is required");
    return Object.freeze({
        decode: (schema, payload) => client.schemas.call("decodePayload", { schema, payload }),
        encode: (schema, values) => client.schemas.call("encodePayload", { schema, values: valueList(values) }),
    });
}
