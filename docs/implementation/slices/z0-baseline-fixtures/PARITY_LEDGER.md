# Z0 parity ledger

<!-- docs-nav:start -->
[Docs](../../../README.md) · [All contents](../../../CONTENTS.md)
<!-- docs-nav:end -->

Owner for all unresolved rows: slice owner / Pigeon rewrite maintainer. Lua
revision for every row is `16393b43b014ee6d48e0d7284a2ab56bae0c3893`.
The local Zig evidence is workspace revision `646488e4cc8b0bcb499c920b114c6ed6bcf07355`,
Zig `0.16.0`, host target `aarch64-macos.26.7.2`, and these dependency
revisions: libuv `v1.51.0` at `42b4759ef96ea7ca892f8e90ccf71065a435f99a`,
SQLite amalgamation `3530400`, quickjs-ng `v0.11.0`, and local kvstore
`0.1.0`. The remote Zig project revision and its dependency/target evidence
are unavailable; owner: slice owner / Pigeon rewrite maintainer. No normative
disagreement is recorded by this slice.

| ID | Requirement | Lua seam and test evidence | Fixture | Status / follow-up |
| --- | --- | --- | --- | --- |
| BYTES-001 | FIX-BYTES; invariants 4/7 | `lib/lorawan/binary.lua`; `lorawan_binary_test.lua` | `bytes-u16le-known-answer` | covered by runner |
| BYTES-002 | FIX-BYTES | `binary.lua`; truncation assertions in binary tests | `bytes-empty-rejected` | covered by runner |
| BYTES-003 | FIX-BYTES | `binary.lua`; malformed-input assertions in binary tests | `bytes-invalid-hex-rejected` | covered by runner |
| BYTES-004 | FIX-BYTES; invariant 4 | `eui_validator.lua`; `eui_value_test.lua` | `eui-wire-round-trip`, `eui-invalid-uppercase-rejected` | covered by runner |
| BYTES-GAP-FRAME | FIX-BYTES; invariant 4 | `lib/lorawan/frame.lua`; `lorawan_frame_codec_test.lua` | none | explicit gap: frame encode/decode and truncated-frame matrix require a native-capable fixture seam; owner to add before Z1 |
| BYTES-GAP-SEMTECH | FIX-BYTES; invariant 7 | `apps/gateway/semtech_codec.lua`; `semtech_codec_test.lua` | none | explicit gap: Semtech UDP header/payload vectors and malformed datagrams require transport fixture support; owner to add before Z1 |
| BYTES-GAP-NATIVE | FIX-BYTES; invariants 4/7 | `native/libpigeon-lorawan/`; native unit tests and ABI header | none | explicit gap: native ABI byte vectors and bounds/status cases require the native fixture runner; owner to add before Z1 |
| COUNTERS-001 | FIX-COUNTERS; invariant 3 | `frame_counter.lua`; counter policy/accept tests | `counter-first-use` | covered |
| COUNTERS-002 | FIX-COUNTERS; invariants 3/4 | `frame_counter.lua`; counter tests | `counter-replay-does-not-advance`, `counter-gap-rejected` | covered; repository transaction effect remains gap |
| COUNTERS-003 | FIX-COUNTERS | `frame_counter.lua`; session counter tests | `counter-rollover`, `counter-exhaustion` | covered |
| COUNTERS-004 | FIX-COUNTERS; invariants 3/4 | `frame_counter.lua`; `lorawan_frame_counter_test.lua` | `counter-advance`, `counter-downlink-allocation` | covered by runner; repository transaction effect remains gap |
| COUNTERS-005 | FIX-COUNTERS | `frame_counter.lua`; invalid-input assertions | `counter-invalid-width` | covered by runner; width is rejected before policy evaluation |
| TENANTS-001 | FIX-TENANTS; invariant 3 | `tenant_id_validator.lua`; `tenant_id_test.lua` | `tenant-valid-id`, `tenant-invalid-empty` | covered; normalization semantics require owner decision |
| TENANTS-002 | FIX-TENANTS; invariant 3 | `session_selection.lua`, tenant repositories; resolution tests | `tenant-colliding-devaddr-isolated` | contract vector only; repository execution gap |
| TENANTS-GAP-GATEWAY-OWNERSHIP | FIX-TENANTS; invariant 3 | `lib/tenancy/gateway_access.lua`; `gateway_database_authority_test.lua` | none | explicit gap: owned-versus-unowned gateway selection needs a repository fixture; owner to add before Z1 |
| TENANTS-GAP-DISABLED-MISSING | FIX-TENANTS; invariant 3 | `lib/tenancy/session_selection.lua`; tenant-resolution tests | none | explicit gap: disabled and missing candidate outcomes need separate deterministic vectors; owner to add before Z1 |
| TENANTS-GAP-AMBIGUOUS | FIX-TENANTS; invariant 3 | `lib/tenancy/resolution.lua`; `tenant_resolution_test.lua` | none | explicit gap: ambiguous candidate rejection needs a deterministic repository vector; owner to add before Z1 |
| TENANTS-GAP-NORMALIZATION | FIX-TENANTS; invariant 3 | `lib/tenancy/tenant_id.lua`, `tenant_id_validator.lua`; `tenant_id_test.lua` | none | explicit gap: normalized identifier input/output semantics require an owner decision and vector before Z1 |
| TENANTS-GAP-LOOKUP-UPDATE | FIX-TENANTS; invariant 3 | tenant/session/gateway repositories; management and provisioning tests | none | explicit gap: cross-tenant lookup and update attempts need before/after isolation evidence; owner to add before Z1 |
| DURABLE-001 | FIX-DURABLE; invariant 4 | transition repositories, SQLite tests, durable recovery tests | `durable-commit-visible-after-restart` | contract vector; compatible process runner gap |
| DURABLE-002 | FIX-DURABLE; invariant 4 | transition repositories and recovery tests | `durable-rollback-not-visible` | contract vector; compatible process runner gap |
| DURABLE-003 | FIX-DURABLE; invariant 7 | actor durable identity/message and outbox worker tests | `message-identity-preserved-on-retry` | contract vector; transport/retry execution gap |
| DURABLE-GAP-DUPLICATE | FIX-DURABLE; invariants 4/7 | transition repository idempotency and actor recovery tests | none | explicit gap: duplicate logical command must prove one committed effect and stable event/message identity; owner to add before Z1 |
| DURABLE-GAP-INJECTED-FAILURE | FIX-DURABLE; invariant 4 | SQLite/transition fault-injection tests | none | explicit gap: injected failure must prove rollback leaves state/effects unchanged; owner to add before Z1 |
| DURABLE-GAP-LEASE-EXPIRY | FIX-DURABLE; invariant 7 | `apps/connector/outbox_worker.lua`; `outbox_worker_test.lua` | none | explicit gap: fixed-clock lease expiry and reclaim need a durable worker vector; owner to add before Z1 |
| DURABLE-GAP-RETRY | FIX-DURABLE; invariant 7 | `apps/connector/outbox_worker.lua`; `outbox_worker_test.lua` | none | explicit gap: bounded retry and attempt state need a deterministic outbox vector; owner to add before Z1 |
| DURABLE-GAP-DEAD-LETTER | FIX-DURABLE; invariant 7 | `apps/connector/outbox_worker.lua`; `outbox_worker_test.lua` | none | explicit gap: terminal dead-letter effect and identity preservation need a vector; owner to add before Z1 |
| API-001 | FIX-DURABLE; invariant 7 | `docs/api/openapi.yaml`, API management tests | `api-null-distinct-from-absent` | contract vector; endpoint response corpus gap |
| ACT-001 | invariant 7 | `lib/actor/message.lua`, worker protocol tests | `message-identity-preserved-on-retry` | shared with durable row; Zig transport not assessed |

## Required negative/restart evidence

The negative rows are `bytes-empty-rejected`, `eui-invalid-uppercase-rejected`,
`counter-replay-does-not-advance`, `counter-gap-rejected`,
`counter-exhaustion`, `tenant-invalid-empty`, and
`durable-rollback-not-visible`. Restart and redelivery are represented by the
durable contract rows, but their Lua process execution is an explicit gap until
a compatible Luvit/native environment is available. No normative disagreement
was resolved by this slice; any future disagreement must add an owner and a
resolution before changing expected output.

## Commands and evidence state

The exact runner command is:

```sh
cd pigeon-lns-lua
./.tools/luvit scripts/z0-fixtures.lua parity/z0/fixtures.json
```

On this host the runner executes twice and emits byte-identical canonical JSON;
the coding handoff records the exact output check. `zig version` reports
`0.16.0`; `zig env` reports the host target `aarch64-macos.26.7.2`. The
separate remote Zig project remains unavailable, and StyLua is not installed.
