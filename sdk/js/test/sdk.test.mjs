import assert from "node:assert/strict";
import { Client, createRequestContext, InvalidArgumentError, paginate } from "../src/index.js";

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
