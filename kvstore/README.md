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
