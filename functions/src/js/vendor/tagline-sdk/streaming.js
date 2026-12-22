/** Iterate only application uplinks from the tenant's LNS event cursor. */
export async function* tailUplinks(client, options = {}) {
  if (!client?.events || typeof client.events.tail !== 'function') throw new TypeError('an LNS Client is required');
  for await (const event of client.events.tail(options)) {
    if (!isUplinkEvent(event)) continue;
    yield { event, uplink: event.uplink };
  }
}

export function isUplinkEvent(event) {
  const type = event?.event_type ?? event?.eventType;
  return type === 'APPLICATION_UPLINK' || type === 'application.uplink' || type === 1;
}

/**
 * Project schema-decoded uplink leaves into chart metrics.
 * `mapping` maps public metric names to canonical schema paths, for example
 * `{ temperature: 'temp', humidity: 'humidity', weight: 'weight' }`.
 */
export function metricPoint(event, mapping = {}) {
  if (!isUplinkEvent(event)) throw new TypeError('event must be an application uplink');
  const uplink = event.uplink;
  const decoded = uplink?.payload_decode ?? uplink?.payloadDecode;
  if (!decoded || !['DECODED', 1].includes(decoded.status)) return null;
  const values = decoded.values ?? [];
  const byPath = new Map(values.map((value) => [value.path, value]));
  const metrics = {};
  for (const [name, path] of Object.entries(mapping)) {
    const leaf = byPath.get(path);
    if (!leaf) continue;
    const value = leaf.normalized_value ?? leaf.integer_value ?? leaf.boolean_value;
    if (typeof value !== 'number' && typeof value !== 'boolean') continue;
    metrics[name] = { value, ...(leaf.unit ? { unit: leaf.unit } : {}), path };
  }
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
export async function streamUplinks(client, { channel, publish, mapping = {}, ...tailOptions } = {}) {
  if (typeof publish !== 'function') throw new TypeError('publish from tagline:events is required');
  if (typeof channel !== 'string' || !/^[a-z0-9][a-z0-9._-]{0,63}$/.test(channel)) throw new TypeError('channel must be a stream channel name');
  for await (const { event } of tailUplinks(client, tailOptions)) {
    const point = metricPoint(event, mapping);
    if (point) await publish(`stream:${channel}`, 'point', point);
  }
}

/** Schema-directed helpers for raw uplink decode and typed downlink encoding. */
export function payloadCodec(client) {
  if (!client?.schemas || typeof client.schemas.call !== 'function') throw new TypeError('an LNS Client is required');
  return Object.freeze({
    decode: (schema, payload) => client.schemas.call('decodePayload', { schema, payload }),
    encode: (schema, values) => client.schemas.call('encodePayload', { schema, values }),
  });
}
