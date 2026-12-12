# Z0 discovery report

<!-- docs-nav:start -->
[Docs](../../../README.md) · [All contents](../../../CONTENTS.md)

<details>
<summary>On this page</summary>

- [Frozen references](#frozen-references)
- [Lua inventory](#lua-inventory)
- [Runner contract](#runner-contract)
- [Zig foundation assessment](#zig-foundation-assessment)

</details>
<!-- docs-nav:end -->

## Frozen references

| Reference | Revision or profile | Evidence | Status |
| --- | --- | --- | --- |
| Lua Pigeon baseline | `16393b43b014ee6d48e0d7284a2ab56bae0c3893` | `git -C pigeon-lns-lua rev-parse HEAD` | frozen for this export |
| Zig workspace | `646488e4cc8b0bcb499c920b114c6ed6bcf07355` | `git rev-parse HEAD` | local foundation only |
| Zig compiler | Zig 0.16.0, `aarch64-macos.26.7.2` host | `zig version`, `zig env` | observed; not a target qualification |
| Zig dependencies | libuv `v1.51.0` / `42b4759ef96ea7ca892f8e90ccf71065a435f99a`; SQLite amalgamation `3530400`; quickjs-ng `v0.11.0`; local kvstore `0.1.0` | `build.zig.zon`, `kvstore/build.zig.zon`, `quickjs/build.zig.zon` | local manifest evidence only |
| Lua protocol profile | LoRaWAN 1.0.4, EU868, Class A, OTAA | Lua rewrite docs and `parity/z0/fixtures.json` | baseline profile |

The separate remote Zig project named by the rewrite ADR is not available in
this checkout. The local Zig workspace is therefore evidence of reusable
foundations, not proof of remote-project parity or deployment support.

## Lua inventory

| Boundary | Authoritative seams | Existing focused evidence | Z0 fixture coverage |
| --- | --- | --- | --- |
| Bytes and EUIs | `lib/lorawan/binary.lua`, `lib/lorawan/eui_validator.lua`, native ABI | `tests/unit/lorawan_binary_test.lua`, `eui_value_test.lua`, `lorawan_frame_codec_test.lua`, `semtech_codec_test.lua`, native tests | known-answer, empty/truncated, EUI round trip and invalid value |
| Counters | `lib/lorawan/frame_counter.lua`, `apps/repository/uplink_repository.lua`, session/downlink transitions | `lorawan_frame_counter_test.lua`, `frame_counter_policy_test.lua`, `frame_counter_accept_test.lua`, `session_counter_test.lua`, transition integration | first use, replay, gap, rollover, exhaustion |
| Tenancy | `lib/tenancy/*`, tenant/gateway/session repositories, migrations | `tenant_id_test.lua`, `tenant_resolution_test.lua`, `tenant_resolution_repo_test.lua`, `gateway_database_authority_test.lua`, `management_tenant_test.lua` | valid/invalid ID and colliding DevAddr isolation contract |
| Durability | storage/transition repositories, actor durable identity, `apps/connector/outbox_worker.lua` | `sqlite_test.lua`, `transition_repo_test.lua`, `durable_actor_recovery_test.lua`, `actor_recovery_test.lua`, `outbox_worker_test.lua` | commit, rollback, restart, redelivery identity contracts |
| HTTP/API | `docs/api/openapi.yaml`, `apps/api/*`, management repositories | `management_api_test.lua`, endpoint audit | null-versus-absent response contract; endpoint inventory remains a gap |
| Actor/messages | `lib/actor/*`, `lib/messaging/*` | actor, worker protocol, correlation and recovery tests | identity preservation contract; transport execution remains a gap |

## Runner contract

The corpus is JSON with `schema_version`, frozen source metadata, and sorted
`fixture_id` results. Wire bytes are lowercase hex; widths are explicit in the
input; `null_fields` distinguishes JSON null from an absent key. The runner is
observational and only imports pure Lua policy modules. It fails closed on an
unsupported operation or a result mismatch and writes no database, production
`var/data`, process, secret, or generated identifier.

The checked-in Luvit executable runs on this aarch64 macOS host. The runner's
successful Lua execution and repeated-output gate are therefore observable in
the coding handoff; StyLua remains unavailable on this host, so formatter
evidence is still pending a compatible toolchain.

## Zig foundation assessment

The local workspace contains bounded ZeroMQ actors with mandatory tenant and
message IDs (`src/lib/actor/actor.zig`, test `zeroMQ actors receive
tenant-aware messages and stop`), a SQLite transaction API (`src/lib/db.zig`,
`src/lib/db/sqlite/storage.zig`), typed KV repositories
(`src/app/repository/impl/kv_repository.zig`, reopen test), and a
transactional outbox/relay (`src/app/repository/impl/outbox_repository.zig`,
claim/recovery tests; `src/app/outbox/relay.zig`, worker test). These are
candidates for later slices, supported by the local manifest and source/test
paths above, not proof of Pigeon parity. The separate remote Zig project is
unavailable, so its revision, dependencies, actor ownership, restart/recovery,
target packaging, and deployment limits are explicit unavailable deviations
owned by the slice owner / Pigeon rewrite maintainer. No Zig traffic, storage,
or connector implementation was added in Z0.
