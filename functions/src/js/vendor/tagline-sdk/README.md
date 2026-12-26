# Tagline JavaScript SDK

These runtime-neutral ES modules are vendored from
`tagline-lns/tagline-js-sdk` at commit `2e2191e2`. The Lambda runtime compiles
them as built-in modules during its build:

- `tagline:lns` exports the public LNS client API.
- `tagline:lns-admin` exports the private reconciler admin API.

Internal SDK imports use `tagline:lns/*` specifiers because the host resolves
built-ins by exact module name. When updating this copy, copy the upstream
`src/tagline/*.js` files and rewrite the four relative imports in `index.js`
and `client.js` to the corresponding `tagline:lns/*` names.

The Lambda copy also exposes `tagline:lns/streaming`: `tailUplinks` filters the
LNS event cursor to application uplinks, `metricPoint` projects decoded schema
paths to chart metrics, `streamUplinks` publishes those points through a
provided stream publisher, and `payloadCodec` wraps schema-directed decode and
encode calls. See `functions/examples/lns-payload-stream.js` and
`functions/examples/lns-payload-dashboard.js`.

The Lambda host supplies `rpc.call(service, method, args)` through
`tagline:lns/rpc`; `new Client()` uses it by default. The native adapter binds
each call to the invoking Lambda tenant and keeps the operator API key outside
JavaScript. The direct SDK constructor still accepts an explicit adapter and
API key for non-Lambda runtimes. The current native dispatcher supports
gateway list/read, device list, and event polling. Secure request and
idempotency IDs use the platform's `tagline:crypto` module.

The private `tagline:lns-admin` client also uses a host adapter by default.
It is restricted to the `_default` tenant. The host routes orchestrator
operations to the configured `OrchestratorService` socket and routes a
limited allowlist of cross-tenant LNS operations through the server's LNS RPC
connection. Operator credentials stay in server configuration. Set
`TAGLINE_ORCHESTRATOR_RPC_UNIX` and `TAGLINE_ORCHESTRATOR_RPC_API_KEY`
together, and configure the normal LNS RPC connection for LNS management.
The cross-tenant allowlist covers tenant bootstrap/removal and gateway,
device, device profile, device group, application, area, and network policy
operations used by the platform admin page.

Tenant HTTP functions can opt out of platform Basic Auth with `--public` and
authenticate inside the handler with `basicAuth`, `jwtAuth`, or `apiKey` from
`tagline:http`. The payload dashboard uses `basicAuth` with the tenant ID as
the username and the tenant secret `dashboard-password` as its password. Set
that secret before deploying the example dashboard.
