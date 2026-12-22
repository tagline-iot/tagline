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

The SDK expects an `rpc.call(service, method, args)` adapter and
`globalThis.crypto.getRandomValues`; networking and Thrift transport remain
provided by the Lambda host.
