import assert from "node:assert/strict";
import {
    Client,
    createRequestContext,
    InvalidArgumentError,
    metricPoint,
    paginate,
    payloadBytes,
    payloadCodec,
    payloadValues,
} from "../src/index.js";

assert.throws(() => createRequestContext("", {}), TypeError);
assert.throws(() => createRequestContext("secret", { actingTenantId: "BAD" }), TypeError);
assert.equal(createRequestContext("secret", { requestId: "req-1" }).request_id, "req-1");

const values = [];
for await (const value of paginate(async ({ cursor }) =>
    cursor == null ? { items: [1, 2], next_cursor: "next" } : { items: [3], next_cursor: null },
))
    values.push(value);
assert.deepEqual(values, [1, 2, 3]);

const requests = [];
let failures = 1;
const client = new Client({
    apiKey: "secret",
    retry: { attempts: 2, sleep: async () => {}, random: () => 0 },
    rpc: {
        async call(service, method, args) {
            requests.push({ service, method, args });
            if (failures-- > 0) throw { kind: "transport" };
            return { ok: true };
        },
    },
});
await client.devices.call("getDevice", { dev_eui: "0102030405060708" }, { retryable: true });
assert.equal(requests.length, 2);
assert.equal(requests[0].args.ctx.idempotency_key, requests[1].args.ctx.idempotency_key);
assert.notEqual(requests[0].args.ctx.request_id, requests[1].args.ctx.request_id);

const rejected = new Client({
    apiKey: "secret",
    rpc: {
        async call() {
            throw { kind: "invalid_argument", field: "x", reason: "bad" };
        },
    },
});
await assert.rejects(rejected.devices.call("getDevice", {}), InvalidArgumentError);

const tailCalls = [];
const tailClient = new Client({
    apiKey: "secret",
    rpc: {
        async call(_service, _method, args) {
            tailCalls.push(args.after_cursor);
            return tailCalls.length === 1
                ? { events: [{ cursor: "c1" }], next_cursor: "c1", truncated: false }
                : { events: [], next_cursor: "c1", truncated: false };
        },
    },
});
const iterator = tailClient.events.tail({ waitMs: 0 });
assert.equal((await iterator.next()).value.cursor, "c1");
assert.equal((await iterator.next()).done, true);
assert.deepEqual(tailCalls, ["", "c1"]);

const leaves = [
    { path: "level", integer_value: 215 },
    { path: "valves[0].open", boolean_value: true },
    { path: "valves[1].open", boolean_value: false },
    { path: "tag", bytes_value: [1, 255] },
];
const fields = {
    level: 215,
    valves: [{ open: true }, { open: false }],
    tag: new Uint8Array([1, 255]),
};
assert.deepEqual(payloadValues(fields), leaves);
for (const wrong of [{ level: 21.5 }, { level: "215" }, { level: null }, null, "x"])
    assert.throws(() => payloadValues(wrong), TypeError);

const encoded = [];
const codec = payloadCodec(
    new Client({ apiKey: "secret", rpc: { call: async (...call) => encoded.push(call[2].values) } }),
);
await codec.encode({ schema_id: "tank", version: 1 }, fields);
await codec.encode({ schema_id: "tank", version: 1 }, leaves);
assert.deepEqual(encoded, [leaves, leaves]);

assert.deepEqual([...payloadBytes("\0a%é€")], [0, 97, 37, 195, 169, 226, 130, 172]);
assert.deepEqual([...payloadBytes("")], []);
assert.deepEqual([...payloadBytes([0, 215])], [0, 215]);
// A payload that happens to be valid UTF-8 arrives as a string.
const point = metricPoint(
    { event_type: "APPLICATION_UPLINK", uplink: { payload: "\u0001\u0002" } },
    { level: { offset: 0, width: 2 } },
);
assert.equal(point.metrics.level.value, 258);
