# Tagline JavaScript SDK

A client for the Tagline LNS API. It is plain ES modules with no dependencies,
and runs in two places from the same source:

- **Node.js and other hosts**, as the package `@tagline/js-sdk`.
- **Tagline functions (Lambda)**, as the built-in modules `tagline:lns` and
  `tagline:lns-admin`. The build of the server compiles them in.

## Build

From the repository root:

```sh
make tagline-sdk-js         # writes the package to output/sdk/js
make tagline-sdk-js-test    # needs Node.js; NODE=/path/to/node picks one
```

Use the result in another project with `npm install /path/to/output/sdk/js`,
or make an archive of it with `npm pack`.

## When the IDL changes

Run `make tagline-sdk-js-test`. Every build reads `idl/` and generates two
modules, which are never committed:

| Module | From | Holds |
|---|---|---|
| `contract.js` | `idl/tagline/v1/*.thrift` | services, methods, arguments, exceptions, enums |
| `admin-contract.js` | `idl/tagline/admin/v1/orchestrator.thrift` | the same of the admin API |

The server build does this too, so functions get the change with the next
server. What you have to do by hand:

| Change | SDK |
|---|---|
| New service, method, argument, enum or enum value | Nothing: `client.<service>.<method>()` and `enums` have it |
| New struct field | Nothing: structs are passed on as they are |
| New exception | A test fails until `src/errors.js` (or `src/admin.js`) has a class for it |
| New or changed method of the admin API | A test fails until `AdminClient` in `src/admin.js` has it |
| New IDL file in `v1/` | A test fails until `api_files` in `build.zig` lists it |

Lambda functions can only call the methods that the server's adapter forwards
(see [In a function](#in-a-function)); a new IDL method also needs a line there.

## Client

```js
import { Client, enums } from "@tagline/js-sdk";

const client = new Client({ rpc, apiKey, actingTenantId: "tenant-1" });

const device = await client.devices.getDevice({ dev_eui: "0102030405060708" });
const page = await client.devices.fetchPage("listDevices", { pageSize: 50 });
for await (const device of client.devices.list("listDevices", { itemKey: "devices" })) use(device);
for await (const event of client.events.tail({ after: savedCursor, onCursor: saveCursor })) {
    await handle(event);
}
```

The client has a property for each service: `tenants`, `users`, `apiKeys`,
`networkPolicies`, `areas`, `gateways`, `deviceGroups`, `deviceProfiles`,
`devices`, `applications`, `uplinks`, `downlinks`, `events`, `schemas` and
`system`. Its methods and their argument names are those of the IDL. An
argument the IDL does not have throws a `TypeError`.

- `method(args, options)` makes one call. For creates and enqueues, set
  `{ retryable: true }`: the call gets an idempotency key and is retried when
  the transport fails or the server is overloaded. Pass `idempotencyKey` to
  keep a key across restarts.
- `fetchPage(method, { pageSize, cursor })` reads one page.
- `list(method, { itemKey })` iterates all pages. `itemKey` is the field of the
  page that holds the items.
- `events.tail()` follows the event log, with `onCursor` and `onTruncated`.
- `call(method, args)` calls a method by name, without checking it.

Errors are subclasses of `TaglineError`, such as `NotFoundError`.
`enums.GatewayTransport.BASIC_STATION` is the number the IDL gives a value.

`tailUplinks`, `metricPoint`, `streamUplinks` and `payloadCodec` turn uplinks
into chart points and decode payloads. `payloadBytes` gives the bytes of a
binary field of a response, such as `application_payload`.

## The RPC adapter

The SDK opens no sockets. Outside Tagline functions, the host passes `rpc`:

- `rpc.call(service, method, args)` makes one framed Thrift Binary Protocol
  call, multiplexed by service name, and returns a promise of the result.
- It rejects with an object that has `kind`, the exception's name in snake case
  (`not_found`), and the exception's fields. `transport` and `application` are
  the kinds of failures that are not in the IDL.

Send API keys only over a Unix socket or verified TLS, and keep them out of
logs and errors. The host needs `globalThis.crypto.getRandomValues`.

## Admin client

```js
import { AdminClient } from "@tagline/js-sdk/admin";

const admin = new AdminClient({ rpc: adminRpc, apiKey: adminKey });
const status = await admin.waitReady("tenant-a", 1, 30_000);
const issued = await admin.issueTenantKey({
    tenantId: "tenant-a", name: "application", scopes: ["devices:read"], operationId: "issue-1",
});
saveSecret(issued.secret); // returned once; never log it
```

`AdminClient` calls the reconciler's `OrchestratorService`. Key objects leave
their secret out of `toString()` and JSON. `waitReady()` gives the adapter a
longer `timeoutMs`, up to 65 seconds. `submitIntent()` can retry transport
failures with the same operation ID. `TenantIntent.station` needs admin API 1.1;
older reconcilers raise `UnsupportedByReconcilerError`.

Its LNS methods (`listLnsTenants`, `createGateway`, `createDevice` and others)
call `LnsAdminService`, which only the Tagline server's adapter provides.

Payload schemas are managed the same way. A schema version never changes, and
`deletePayloadSchema` deletes it only if no binding, uplink or downlink uses it.
A binding selects the version for a device profile, direction and FPort. Uplinks
are linked to the version bound when they arrive.

```js
import { enums } from "@tagline/js-sdk"; // the admin module has enums of its own

const schema = await admin.registerPayloadSchema("tenant-a", {
    format: "wiretype/1", id: "tank", version: 1, byte_order: "big", max_length: 2,
    fields: [{ name: "level", type: { kind: "uint", bits: 16 }, scale: "0.1", unit: "m" }],
});
const { bindings } = await admin.listPayloadBindings("tenant-a", "sensor");
await admin.putPayloadBinding("tenant-a", {
    key: { device_profile_id: "sensor", direction: enums.PayloadDirection.UPLINK, fport: 7 },
    schema: schema.ref,
    // Left out to create the binding; its current revision to replace it.
    expected_revision: bindings.find((binding) => binding.fport === 7)?.revision,
});
```

With a schema bound, `listUplinks` and uplink events have the decoded values in
`payload_decode`, and a downlink is sent by the names of its fields. Integers
are raw values: a level of 21.5 m with a scale of 0.1 is 215.

```js
await admin.enqueueTypedDownlink("tenant-a", {
    dev_eui: "00112233445566bb", fport: 7, schema: { schema_id: "tank", version: 1 },
    values: { level: 215 },
});
```

`payloadValues` makes the list of values that the LNS API takes from such an
object, and `payloadCodec(client).encode` accepts both.

A client of the LNS itself has these calls, and `decodePayload` and
`encodePayload` to try a schema, in `client.schemas`. They need a key with the
`schemas:read` and `schemas:write` scopes.

## In a function

```js
import { Client } from "tagline:lns";

const page = await new Client().gateways.listGateways({ page: { limit: 50 } });
```

`new Client()` and `new AdminClient()` need no arguments: the server makes the
calls for the function's tenant, and its API key never reaches JavaScript.

- `tagline:lns` can call `listGateways`, `getGateway`, `listDevices` and
  `events`. `src/app/functions/lns_rpc_dispatcher.zig` lists them.
- `tagline:lns-admin` works only in the `_default` tenant.
  `src/app/functions/orchestrator_rpc_dispatcher.zig` lists its LNS methods. It
  needs `TAGLINE_ORCHESTRATOR_RPC_UNIX` and `TAGLINE_ORCHESTRATOR_RPC_API_KEY`
  for the orchestrator, and the LNS RPC connection for the rest.

See `functions/examples/lns-payload-stream.js` and
`functions/examples/lns-payload-dashboard.js`.

`functions/build.zig` lists the SDK's modules. There, `random.js`, `rpc.js` and
`admin-rpc.js` are replaced by the server's own `tagline:crypto`,
`tagline:lns/rpc` and `tagline:lns/admin-rpc`.
