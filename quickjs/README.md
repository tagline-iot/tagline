# Standalone QuickJS adapter

This root-level Zig package owns the QuickJS-ng engine, reusable FFI, and the
capability-scoped `kvstore` adapter. It is intentionally separate from the
core [`kvstore`](../kvstore/README.md) package.

`src/root.zig` owns the single translated `quickjs.h` API, the C
value/sentinel shim, byte-copy/string-conversion helpers, and the
storage-neutral `OwnedRuntime` and `RootedValue` lifecycle helpers. It has no
SQLite or `kvstore` imports. `src/kvstore.zig` owns capabilities,
tenant/collection scoping, quotas, storage encoding, and `AsyncStore`
completion/lifecycle policy.

## Synchronous transactions and outbox

`TransactionRuntime` is the bounded synchronous bridge for hosts that need a
KV mutation and an outbox event to commit together. The host supplies a
`kvstore.Store`, an existing `Capability`, and a `TransactionPolicy` with one
fixed destination. JavaScript receives only `runtime.transaction()` and can
call `put(key, value)`, `delete(key)`, `enqueue(event_id, event_type,
aggregate_id, payload)`, then exactly one `commit()` or `rollback()`.

The destination is host-owned and cannot be selected or changed by the
script. Event text fields must be non-empty, NUL-free, and within the policy
limits; payloads may be strings or `Uint8Array` values, including empty and
binary values. Event count and aggregate byte quotas are checked before the
core transaction is mutated. All JavaScript buffers are copied before the
call returns. Transaction methods are synchronous and must not be retained
across an arbitrary `await`; the runtime rolls an active transaction back on
`close` or `deinit`.

The host must keep the QuickJS context alive while the adapter delivers or
cancels accepted completions. `OwnedRuntime.deinit` releases its context
before its runtime and is idempotent; `RootedValue.deinit` is idempotent too.
The normal shutdown order is: close the adapter, deliver or cancel accepted
completions on the owner thread, drain dropped completions, join/deinitialize
`AsyncStore`, deinitialize the QuickJS adapter, and only then deinitialize
the standalone runtime owner.

The package consumes `kvstore` and `kvstore_async` through the local
`../kvstore` package dependency. Run its checks with:

```sh
cd quickjs
zig build test
zig build quickjs-example-test
```

The host must keep the QuickJS context alive while the adapter delivers or
cancels accepted completions. The normal shutdown order is: close the adapter,
deliver or cancel accepted completions on the owner thread, drain dropped
completions, join/deinitialize `AsyncStore`, deinitialize the adapter, and only
then deinitialize the standalone runtime owner. Repeated close/deinit calls are
safe.
