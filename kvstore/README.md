# zig-kvstore

This is the standalone synchronous SQLite core package from ADR-002. Its
public entry point is `src/root.zig`, exported by the package module as
`kvstore`.

Run the isolated package check with:

```sh
cd kvstore
zig build test
```

`Store.open` configures WAL mode, `synchronous=FULL`, foreign keys, and a
5-second busy timeout. It applies the supplied contiguous, ordered `Migration`
registry transactionally, recording committed versions in `kvstore_schema`;
`close` is idempotent and must be called by the owner. Operations after close
return `error.Sqlite`. SQLite return codes are translated to the stable `Error`
set exported from the package root; raw SQLite handles are private to the
implementation.

The synchronous CRUD API stores arbitrary bytes, including embedded zero bytes,
non-UTF-8 data, and empty keys or values. `put` copies its borrowed inputs and
replaces the complete value for an existing key. `get` returns `null` for a
missing key or a newly allocated `[]u8`; the caller owns successful results and
must free them with the allocator passed to `get`. `exists` returns `false` for
a missing key, and `delete` returns `false` when it removes nothing.

The package deliberately has no host-runtime, application, or protocol
dependencies. SQLite is compiled from the package's declared amalgamation
dependency.

Each stored row has a durable `u64` version. A new row starts at version 1;
each successful `put`, `delete` of an existing row, CAS replacement, or
increment advances that row once. `version` (also exported as `getVersion`)
returns the current version or `null` for a missing key. `compareAndSwap` takes
an expected version and returns `true` only when it replaced an existing row;
a stale or missing key returns `false` without changing anything.

`increment(key, amount)` is an atomic signed 64-bit counter operation. A
missing key starts at zero, so its result is `amount`; non-counter values are
rejected with `error.InvalidCounter`, and signed overflow with
`error.CounterOverflow`. The nullable SQLite `counter` column is authoritative
and `get` returns its value as an 8-byte big-endian signed integer, preserving
the arbitrary-byte value contract for ordinary `put` values.

`BatchOperation` supports `put`, `delete`, `increment`, and
`compare_and_swap`. `applyBatch` (also exported as `batch`) runs the borrowed
operation slices synchronously inside one `BEGIN IMMEDIATE` transaction. A
CAS mismatch returns `error.CasMismatch` and rolls back all earlier operations;
all other validation, counter, bind, and SQLite errors do the same. Inputs are
borrowed only for the duration of the call and are never retained.

## Expiry and scans

`putWithExpiry(key, value, expires_at_ms)` stores an absolute Unix expiration
time in milliseconds; `null` means no expiry. `get`, `exists`, and `version`
use the current wall clock, while `getAt`, `existsAt`, and `versionAt` accept an
explicit observation time. An expiration at or before the observation time is
invisible. Replacing an expired row with `put` or `putWithExpiry` makes it live
again and advances its stored version; CAS and increment treat an expired row
as missing.

`scan(allocator, prefix, cursor, limit, observed_at_ms)` returns a
`ScanPage` in SQLite BLOB key order. Prefixes and cursors are arbitrary bytes,
including empty and non-UTF-8 values. A non-null cursor is the last returned
key, and the next page contains only keys strictly greater than it; cursors
must belong to the same non-empty prefix. Pages have a positive limit no
greater than `max_scan_limit` (1024). The page owns copied keys, values, and
cursor bytes and must be released with `ScanPage.deinit`. Separate page calls
do not promise a snapshot across concurrent mutations.

`cleanupExpired(observed_at_ms, limit)` deletes expired rows in key order and
returns the actual number removed. Each call deletes no more than `limit`; a
zero limit is a no-op. Cleanup is synchronous and transactional. Expiry and
the internal update timestamp are migrated onto databases created by earlier
package versions without changing existing values or versions.

## Asynchronous worker

`src/async.zig` exports `AsyncStore` through the `kvstore_async` build module.
It owns one SQLite `Store` and one dedicated worker thread. `init` takes a
database path, migrations, a host-loop `post` function, and a queue capacity;
the recommended capacity is `16`. Submission methods are non-blocking and
return `error.QueueFull`, `error.Closed`, or `error.OutOfMemory` when work is
not admitted.

`submitPut`, `submitGet`, `submitDelete`, `submitBatch`, and `submitScan` copy
all keys, values, prefixes, cursors, and batch fields before returning. Each
accepted request produces exactly one `Completion`, whose `result` is either
the operation result or a core `kvstore.Error`. `get` values and scan pages
belong to the completion and are released by `Completion.deliver`; a host
poster that rejects a completion must not retain it. A poster must enqueue the
value and later call `deliver` on its host-loop thread. It must not invoke the
completion callback inline from submission or from the storage worker. If
`post` returns `false`, the adapter releases that completion and enters the
closed state: later submissions return `error.Closed`, while already accepted
requests drain and release their failed-post completions too.

`close` stops admission without joining and drains already accepted work.
`deinit` is the lifecycle-owner operation: it calls `close`, joins the worker,
and frees queue/request state. It is safe to call `close` repeatedly. Because
posted completions are owned by the host poster after `post` returns `true`,
the poster must drain or cancel them according to its own host-loop lifetime
before releasing callback context. `AsyncStore` deliberately has no libuv
dependency; an application can implement `post` with `uv_async_send` and a
host-owned completion queue.

## QuickJS collections

`src/quickjs.zig` is the concrete QuickJS-ng binding above `AsyncStore`.
The host creates a `Capability` from a non-empty tenant, opaque token, and
fixed collection name, then creates a `Runtime` and hands JavaScript only the
value returned by `Runtime.collection()`. Tenant and collection identity are
copied into an injective private prefix before JavaScript receives the object;
script input cannot select either identity. The binding never accepts SQL, a
SQLite pointer, a tenant lookup, or a mutable global capability registry.
Tenant and collection names must be non-empty, at most 128 bytes, and must not
contain NUL bytes.

`Runtime.initWithPolicy` accepts a configurable `QuotaPolicy`. Its defaults
bound keys to 1 KiB, encoded values to 64 KiB, one copied request to 65 KiB,
and aggregate queued bytes for that capability to 65 KiB. The capability
budget is independent for each host-issued tenant/collection binding.
`AsyncStore.initWithLimits` additionally bounds aggregate copied request bytes
for the shared worker; `QueuedBytesFull` is distinct from a count-based
`QueueFull`. A reservation is released exactly once when the completion is
delivered, dropped, cancelled, or released during queue shutdown. Quota
failures are reported to JavaScript as a stable `RangeError` with `storage
quota exceeded`, before queue admission or SQLite work.

The JavaScript operations are `put(key, value)`, `get(key)`,
`delete(key)`, and `scan(prefix, limit)`. Each returns a native Promise.
Keys and scan prefixes accept either strings or `Uint8Array` values. Strings
are converted to their QuickJS byte representation; `Uint8Array` keys are
copied byte-for-byte, including empty, embedded-zero, and non-UTF-8 keys.
Scan entries always expose their `key` as a fresh `Uint8Array`, preserving the
full key bytes regardless of how the key was submitted.
JSON-compatible values are serialized with `JSON.stringify`; `Uint8Array`
values preserve arbitrary bytes, including empty values and embedded zeros.
Stored values carry a private one-byte type tag that is removed before
delivery.

The embedding must deliver completions on its runtime thread. Promise resolver
functions remain rooted in `Runtime` pending state until completion or failed
post. If the host poster rejects a completion, `AsyncStore` retains it in its
dropped-completion queue; the owner must call `store.drainDropped()` on the
runtime thread so the adapter can reject that Promise exactly once. Shutdown
is owner-controlled: call `Runtime.close`, deliver or cancel every completion
accepted by the host poster, call `store.drainDropped()`, join the
`AsyncStore`, then call `Runtime.deinit`. To cancel an accepted completion that
will not be delivered, remove it from the host queue and pass it to
`Runtime.cancelCompletion` on the runtime thread; this rejects its Promise and
releases its result exactly once. Repeated close and deinit are safe; the small
`AsyncStore` lifecycle handle is retained after its owned queue and worker state
are released, so stale repeated calls cannot dereference freed storage. Late
completions are discarded without dereferencing a freed QuickJS runtime. A
collection object may outlive `Runtime.deinit`; its finalizer releases the
deferred binding state, and methods after close reject.
The package pins QuickJS-ng in `build.zig.zon` and builds its engine sources
plus the small C value-conversion shim.
