import assert from "node:assert/strict";
import {
    AdminClient,
    CreatedAdminKey,
    IssuedTenantKey,
    UnsupportedByReconcilerError,
} from "../src/admin.js";

const calls = [];
const client = new AdminClient({
    apiKey: "private-admin-key",
    rpc: {
        async call(service, method, args, options) {
            calls.push({ service, method, args, options });
            if (method === "issueTenantKey")
                return { tenant_id: "tenant-a", key_id: "key-1", secret: "tgl_once" };
            if (method === "createAdminKey")
                return { key: { key_id: "admin-1" }, secret: "tgl_admin_once" };
            if (method === "getReconcilerInfo") return { admin_api_version: "1.0" };
            return { ok: true };
        },
    },
});
assert.match(client.toString(), /redacted/);
assert.deepEqual(await client.getStatus("tenant-a"), { ok: true });
assert.equal(calls[0].service, "OrchestratorService");
assert.equal(calls[0].args.ctx.api_key, "private-admin-key");
assert.equal(calls[0].options.timeoutMs, 10_000);
assert.throws(() => client.listTenants({ limit: 0 }), TypeError);
assert.equal((await client.listTenants({ limit: 500 })).ok, true);
await assert.rejects(
    client.submitIntent({
        tenantId: "tenant-a",
        generation: 1,
        intent: 1,
        imageDigest: "sha256:x",
        memoryMiB: 64,
        cpuMillis: 100,
        operationId: "op-1",
        station: { muxEui: "0102030405060708" },
    }),
    UnsupportedByReconcilerError,
);

const issued = await client.issueTenantKey({
    tenantId: "tenant-a",
    name: "svc",
    scopes: ["devices:read"],
    operationId: "op-2",
});
assert.ok(issued instanceof IssuedTenantKey);
assert.equal(issued.secret, "tgl_once");
assert.doesNotMatch(issued.toString(), /tgl_once/);
assert.doesNotMatch(JSON.stringify(issued), /tgl_once/);
const created = await client.createAdminKey({ name: "ops", scopes: ["orchestrator:read"] });
assert.ok(created instanceof CreatedAdminKey);
assert.equal(created.secret, "tgl_admin_once");
assert.doesNotMatch(created.toString(), /tgl_admin_once/);
assert.equal(calls.at(-1).method, "createAdminKey");
