// Checks that the hand-written parts of the SDK cover the whole IDL. A change
// of the contract that needs new SDK code fails here.
import assert from "node:assert/strict";
import { readdir, readFile } from "node:fs/promises";
import { test } from "node:test";
import * as adminContract from "../src/admin-contract.js";
import { AdminClient, AdminTransportError } from "../src/admin.js";
import * as contract from "../src/contract.js";
import { Client, enums, mapRpcError, TransportError } from "../src/index.js";

// `zig build test` puts the IDL beside the tests.
const api = new URL("../idl/v1/", import.meta.url);

/** The kind of an error in an RPC adapter: `NotFound` is `not_found`. */
const kind = (exception) => exception.replace(/(?!^)[A-Z]/g, "_$&").toLowerCase();

/** An adapter that records its calls and answers all of them. */
function recorder() {
    const calls = [];
    const call = async (service, method, args) => {
        calls.push({ service, method, args });
        return { admin_api_version: "9.0" };
    };
    return { calls, call };
}

test("every IDL file of the public API is in the contract", async () => {
    const declared = { service: [], exception: [], enum: [] };
    for (const file of await readdir(api)) {
        const source = await readFile(new URL(file, api), "utf8");
        for (const [, keyword, name] of source.matchAll(/^(service|exception|enum) (\w+)/gm))
            declared[keyword].push(name);
    }
    assert.ok(declared.service.length > 0);
    assert.deepEqual(Object.keys(contract.services).sort(), declared.service.sort());
    assert.deepEqual(Object.keys(contract.exceptions).sort(), declared.exception.sort());
    assert.deepEqual(Object.keys(contract.enums).sort(), declared.enum.sort());
});

test("the client has a property for every service", () => {
    const client = new Client({ rpc: recorder(), apiKey: "secret" });
    const properties = Object.fromEntries(
        Object.entries(client)
            .filter(([, value]) => value?.service)
            .map(([name, value]) => [value.service, name]),
    );
    assert.deepEqual(properties, {
        TenantService: "tenants",
        UserService: "users",
        ApiKeyService: "apiKeys",
        NetworkPolicyService: "networkPolicies",
        AreaService: "areas",
        GatewayService: "gateways",
        DeviceGroupService: "deviceGroups",
        DeviceProfileService: "deviceProfiles",
        DeviceService: "devices",
        ApplicationService: "applications",
        UplinkService: "uplinks",
        DownlinkService: "downlinks",
        EventService: "events",
        PayloadSchemaService: "schemas",
        SystemService: "system",
    });
});

test("a service method sends the arguments of the IDL and rejects others", async () => {
    const rpc = recorder();
    const client = new Client({ rpc, apiKey: "secret", actingTenantId: "acme" });
    await client.devices.getDevice({ dev_eui: "0102030405060708" });
    const { ctx, ...args } = rpc.calls[0].args;
    assert.equal(rpc.calls[0].service, "DeviceService");
    assert.equal(rpc.calls[0].method, "getDevice");
    assert.equal(ctx.acting_tenant_id, "acme");
    assert.deepEqual(args, { dev_eui: "0102030405060708" });
    assert.throws(() => client.devices.getDevice({ devEui: "x" }), /no argument 'devEui'.*dev_eui/);
    assert.equal(rpc.calls.length, 1);
});

test("enums have the numbers of the IDL", () => {
    assert.equal(enums.GatewayTransport.BASIC_STATION, 2);
    assert.equal(enums.EventType.APPLICATION_UPLINK, 1);
});

test("every exception of the public API has an error class", () => {
    for (const exception of Object.keys(contract.exceptions)) {
        const error = mapRpcError({ kind: kind(exception), dependents: [] }, "r1");
        assert.ok(!(error instanceof TransportError), `${exception} is not mapped`);
    }
});

test("every exception of the admin API has an error class", async () => {
    for (const exception of Object.keys(adminContract.exceptions)) {
        const call = async () => {
            throw { kind: kind(exception) };
        };
        const admin = new AdminClient({ rpc: { call }, apiKey: "secret" });
        await assert.rejects(admin.getStatus("acme"), (error) => {
            assert.ok(!(error instanceof AdminTransportError), `${exception} is not mapped`);
            return true;
        });
    }
});

test("the admin client covers the admin API with the arguments of the IDL", async () => {
    const rpc = recorder();
    const admin = new AdminClient({ rpc, apiKey: "secret" });
    const device = { app_key_hex: "0".repeat(32) };
    const special = {
        submitIntent: [{}],
        waitReady: ["acme", 1, 1000],
        issueTenantKey: [{ scopes: [] }],
        createAdminKey: [{ scopes: [] }],
        createDevice: ["acme", device],
        enqueueTypedDownlink: ["acme", { values: {} }],
    };
    const names = Object.getOwnPropertyNames(AdminClient.prototype).filter(
        (name) => !["constructor", "toString"].includes(name),
    );
    for (const name of names) {
        const paged = /^list/.test(name) && !/^list(Lns)?Tenants$/.test(name);
        await admin[name](
            ...(special[name] ?? (paged ? ["acme"] : /^list/.test(name) ? [] : [{}])),
        );
    }

    const covered = new Set();
    for (const { service, method, args } of rpc.calls) {
        const lns = service === "LnsAdminService";
        const [owner, name] = lns ? method.split(".") : [service, method];
        const expected = (lns ? contract : adminContract).services[owner]?.[name];
        assert.ok(expected, `${owner}.${name} is not in the IDL`);
        const sent = Object.keys(lns ? args.args : args).filter((name) => name !== "ctx");
        assert.deepEqual(sent.sort(), [...expected.args].sort(), `${owner}.${name}`);
        if (!lns) covered.add(name);
    }
    const all = Object.keys(adminContract.services.OrchestratorService);
    assert.deepEqual(
        all.filter((name) => !covered.has(name)),
        [],
    );
});
