// Payload schemas: registered and bound through the API of a real server, then
// linked to the uplinks that the gateway hears.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { NEAR, Simulator, thrift, until } from "./simulator.js";

const { bool, i32, i64, list, string, struct } = thrift;
const [UNAUTHENTICATED, DENIED, INVALID] = [1, 2, 3];

const descriptor = (version, field = "level") =>
    JSON.stringify({
        format: "wiretype/1",
        id: "tank",
        version,
        byte_order: "big",
        max_length: 2,
        fields: [{ name: field, type: { kind: "uint", bits: 16 }, scale: "0.1", unit: "m" }],
    });
const ref = (version) => struct({ 1: string("tank"), 2: i32(version) });
// The simulated devices send on port 7.
const key = struct({ 1: string("sensor"), 2: i32(1), 3: i32(7) });
const api = (method, fields, options) => lns.call(`PayloadSchemaService:${method}`, fields, options);
const bind = (version, revision) => api("putBinding", { 2: struct({ 1: key, 2: ref(version), ...(revision && { 3: i64(revision) }) }) });
const text = (value) => value.toString();

/** The fields of the exception that a call ends with, as text. */
const failure = async (call) => {
    const error = await call.then(
        () => new Error("the call succeeded"),
        (error) => error,
    );
    if (!error.exception) throw error;
    const [[id, fields]] = Object.entries(error.exception);
    return { id: Number(id), fields: Object.values(fields).map((value) => (Buffer.isBuffer(value) ? value.toString() : value)) };
};

/** The schema version linked to the last of `count` uplinks; 0 for none. */
const linked = (count) =>
    until(`uplink ${count}`, () => {
        const rows = lns.db.query("SELECT r.schema_version AS version FROM uplink_frames f LEFT JOIN uplink_payload_refs r ON r.uplink_id=f.id ORDER BY f.id").all();
        return rows.length === count ? { version: rows.at(-1).version ?? 0 } : null;
    });

let lns;
beforeAll(async () => {
    lns = await Simulator.start({ sensor: "A" });
}, 30_000);
afterAll(async () => {
    const stopped = await lns?.stop();
    if (stopped) expect(stopped).toEqual({ code: 0, leaks: [] });
});

test("uplinks are linked to the schema version bound to their port", async () => {
    lns.hear(NEAR, 1_000_000, lns.uplink("sensor"));
    expect(await linked(1)).toEqual({ version: 0 });

    const schema = await api("registerSchema", { 2: string(descriptor(1)) }, { idempotencyKey: "tank-1" });
    expect(text(schema[1][3])).toMatch(/^sha256:[0-9a-f]{64}$/);
    expect(await api("registerSchema", { 2: string(descriptor(1)) }, { idempotencyKey: "tank-1" })).toEqual(schema);
    expect(await bind(1)).toMatchObject({ 3: 7, 4: schema[1], 5: 1 });
    lns.hear(NEAR, 5_000_000, lns.uplink("sensor"));
    expect(await linked(2)).toEqual({ version: 1 });

    await api("registerSchema", { 2: string(descriptor(2)) });
    expect(await bind(2, 1)).toMatchObject({ 5: 2 });
    lns.hear(NEAR, 9_000_000, lns.uplink("sensor"));
    expect(await linked(3)).toEqual({ version: 2 });

    await api("deleteBinding", { 2: key, 3: i64(2) });
    lns.hear(NEAR, 13_000_000, lns.uplink("sensor"));
    expect(await linked(4)).toEqual({ version: 0 });
}, 20_000);

test("uplinks and events carry the decoded values", async () => {
    // NO_SCHEMA is 2, DECODED is 1; every uplink holds the bytes of "up".
    const outcome = (decode) => [decode[1], decode[2]?.[2], decode[4]?.map((value) => [text(value[1]), value[3], text(value[6])])];
    const expected = [[2], [1, 1, [["level", 0x7570, "3006.4"]]], [1, 2, [["level", 0x7570, "3006.4"]]], [2]];
    const listed = async (page) => (await lns.call("UplinkService:listUplinks", { 2: struct(page) }))[1];
    const uplinks = await listed({ 1: i32(10) });
    expect(uplinks.map((uplink) => outcome(uplink[15])).reverse()).toEqual(expected.map((row) => [row[0], row[1], row[2]]));
    const one = await lns.call("UplinkService:getUplink", { 2: string(uplinks[1][1]) });
    expect(one).toEqual(uplinks[1]);
    const batch = await lns.call("EventService:poll", { 2: string(""), 3: i32(100), 4: i32(0) });
    expect(batch[1].map((event) => [event[4], ...outcome(event[20][7])])).toEqual(expected.map((row) => [2, row[0], row[1], row[2]]));
});

test("lists are read page by page", async () => {
    await bind(1);
    const first = await api("listSchemas", { 2: struct({ 1: i32(1) }) });
    const second = await api("listSchemas", { 2: struct({ 1: i32(1), 2: string(first[2]) }) });
    expect([...first[1], ...second[1]].map((schema) => schema[1][2])).toEqual([1, 2]);
    expect(second[2]).toBeUndefined();
    expect((await api("listBindings", { 2: string("sensor") }))[1]).toMatchObject([{ 3: 7, 5: 1 }]);
    expect(text((await api("getSchema", { 2: string("tank"), 3: i32(1) }))[4])).toContain('"id":"tank"');
});

test("payloads are decoded and encoded", async () => {
    const decoded = await api("decodePayload", { 2: ref(1), 3: string(Buffer.from([0, 215])) });
    expect(decoded).toMatchObject({ 1: 1, 5: 2 });
    expect({ ...decoded[4][0], 1: text(decoded[4][0][1]), 6: text(decoded[4][0][6]), 8: text(decoded[4][0][8]) }).toEqual({ 1: "level", 2: 1, 3: 215, 6: "21.5", 7: 21.5, 8: "m" });
    const short = await api("decodePayload", { 2: ref(1), 3: string("x") });
    expect(short[1]).toBe(3);
    expect(text(short[3][1])).toBe("truncated");
    const values = list([struct({ 1: string("level"), 2: i64(215) })]);
    expect(await api("encodePayload", { 2: ref(1), 3: values })).toEqual(Buffer.from([0, 215]));
    const wrong = list([struct({ 1: string("level"), 3: bool(true) })]);
    expect(await failure(api("encodePayload", { 2: ref(1), 3: wrong }))).toEqual({ id: INVALID, fields: ["level", "type_mismatch"] });
});

test("mistakes are reported", async () => {
    expect(await failure(api("registerSchema", { 2: string(descriptor(1, "depth")) }))).toEqual({ id: 4, fields: ["immutable_version"] });
    expect(await failure(api("registerSchema", { 2: string("{") }))).toEqual({ id: INVALID, fields: ["", "invalid_json"] });
    expect(await failure(bind(1))).toEqual({ id: 5, fields: ["already_exists", 1] });
    expect(await failure(bind(1, 9))).toEqual({ id: 5, fields: ["revision_mismatch", 1] });
    expect(await failure(bind(3, 1))).toEqual({ id: 4, fields: ["payload_schema", "tank/3"] });
});

test("a downlink is sent by the names of its fields", async () => {
    const typed = (value, fport = 7) =>
        lns.call("DownlinkService:enqueueTypedDownlink", {
            2: struct({
                1: string(lns.devices.sensor.eui),
                2: string(crypto.randomUUID()),
                3: i32(fport),
                4: bool(false),
                5: ref(1),
                6: i32(1),
                8: list([struct({ 1: string("level"), 2: i64(value) })]),
            }),
        });
    expect(await failure(typed(1))).toEqual({ id: INVALID, fields: ["downlink.schema", "schema_not_bound"] });
    await api("putBinding", { 2: struct({ 1: struct({ 1: string("sensor"), 2: i32(2), 3: i32(7) }), 2: ref(1) }) });
    expect(await failure(typed(65536))).toEqual({ id: INVALID, fields: ["level", "out_of_range"] });
    const queued = await typed(0x6869);
    expect(text(queued[8])).toBe("hi");
    expect(queued[17][2]).toBe(1);

    lns.frames.length = 0;
    lns.hear(NEAR, 20_000_000, lns.uplink("sensor"));
    expect((await until("the downlink", () => lns.frames[0])).text).toBe("hi");
    const sent = await lns.call("DownlinkService:getDownlink", { 2: string(queued[1]) });
    expect(sent[17]).toEqual(queued[17]);
    expect(sent[14]).toHaveLength(1);

    const waiting = await typed(1);
    expect((await lns.call("DownlinkService:listDownlinks", {}))[1].map((downlink) => text(downlink[1]))).toEqual([text(waiting[1]), text(queued[1])]);
    expect(await lns.call("DownlinkService:cancelDownlink", { 2: string(waiting[1]) })).toMatchObject({ 1: waiting[1], 10: 8 });
});

test("a schema version is deleted once nothing uses it", async () => {
    const remove = (version) => api("deleteSchema", { 2: string("tank"), 3: i32(version) });
    const error = await remove(1).catch((error) => error);
    const [[id, { 1: dependents }]] = Object.entries(error.exception);
    expect(Number(id)).toBe(5);
    expect(dependents.map((dependent) => text(dependent[1]))).toEqual(["downlink", "payload_binding", "payload_binding", "uplink"]);

    await api("registerSchema", { 2: string(descriptor(4)) });
    await remove(4);
    expect(await failure(remove(4))).toEqual({ id: 4, fields: ["payload_schema", "tank/4"] });
    await api("registerSchema", { 2: string(descriptor(4, "depth")) });
    await remove(4);
});

test("a key needs the scope, and sees only its own tenant", async () => {
    lns.db.exec("INSERT INTO tenants(tenant_id,name) VALUES('other','other')");
    // Hashing a new key takes seconds in a debug build, so they go together.
    const issue = async (scope, tenant) => {
        const created = await lns.call("ApiKeyService:createApiKey", { 2: struct({ 1: string(scope), 3: list([string(scope)]) }) }, { tenant });
        return { key: text(created[2]), tenant: null };
    };
    const [reader, writer, stranger] = await Promise.all([issue("schemas:read", "sim"), issue("schemas:write", "sim"), issue("schemas:read", "other")]);
    const [own, refused, foreign] = await Promise.all([api("listSchemas", {}, reader), failure(api("listSchemas", {}, writer)), api("listSchemas", {}, stranger)]);
    expect(own[1]).toHaveLength(2);
    expect(refused).toEqual({ id: DENIED, fields: ["schemas:read"] });
    expect(foreign[1]).toEqual([]);

    expect(await failure(api("registerSchema", { 2: string(descriptor(3)) }, reader))).toEqual({ id: DENIED, fields: ["schemas:write"] });
    await api("registerSchema", { 2: string(descriptor(3)) }, writer);
    expect(await failure(api("getSchema", { 2: string("tank"), 3: i32(1) }, stranger))).toEqual({ id: 4, fields: ["payload_schema", "tank/1"] });
    expect(await failure(api("listSchemas", {}, { ...writer, key: `${writer.key}0` }))).toEqual({ id: UNAUTHENTICATED, fields: ["invalid"] });
}, 60_000);
