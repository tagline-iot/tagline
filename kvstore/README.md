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
non-UTF-8 data, and empty keys or values. `putRaw` copies its borrowed inputs
and upserts the complete value for an existing key. `insertRaw` is create-only
and returns `error.Constraint` for an existing key without changing it.
`getRaw` returns `null` for a missing key or a newly allocated `[]u8`; the
caller owns successful results and must free them with the allocator passed to
`getRaw`. `exists` returns `false` for a missing key, and `deleteRaw` returns
`false` when it removes nothing.

The package deliberately has no host-runtime, application, or protocol
dependencies. SQLite comes from the shared `dbstore` package
(`../dbstore`), which the application uses too; kvstore calls no SQLite C
API itself. `Store.openShared` attaches a store to an application-owned
`dbstore.Db` and holds that Db's lock for every store operation.

## Synchronous KV transactions and outbox

`Store.beginTransaction()` starts a bounded `BEGIN IMMEDIATE` transaction on
the store's private SQLite connection and returns a `Transaction`. The handle
offers `putRaw(key, value)`, `insertRaw(key, value)`, `deleteRaw(key)`, and `enqueue(event)`, so the KV change
and outbox row commit atomically. `OutboxEvent` contains borrowed
`event_id`, `destination`, `event_type`, `aggregate_id`, and binary `payload`
slices plus optional scheduling timestamps; each is consumed by the synchronous
call and copied by SQLite before the call returns. When omitted, both
timestamps use one captured enqueue-time clock reading. Empty and binary
payloads are supported.

The public shapes are:

```zig
pub const OutboxEvent = struct {
    event_id: []const u8,
    destination: []const u8,
    event_type: []const u8,
    aggregate_id: []const u8,
    payload: []const u8,
    available_at_ms: ?i64 = null,
    created_at_ms: ?i64 = null,
};

pub fn (store: *Store) beginTransaction() Error!Transaction;
pub fn (tx: *Transaction) putRaw(key: []const u8, value: []const u8) Error!void;
pub fn (tx: *Transaction) insertRaw(key: []const u8, value: []const u8) Error!void;
pub fn (tx: *Transaction) deleteRaw(key: []const u8) Error!bool;
pub fn (tx: *Transaction) enqueue(event: OutboxEvent) Error!void;
pub fn (tx: *Transaction) commit() Error!void;
pub fn (tx: *Transaction) rollback() Error!void;
pub fn (store: *Store) getOutboxEvent(allocator: Allocator, event_id: []const u8) Error!?OutboxRecord;
```

All `[]const u8` inputs are borrowed only for the duration of the synchronous
method call; the transaction retains no caller buffers. A successful terminal
call consumes `tx`. Operation errors and commit failures also consume it after
rolling back. A later method call, including a repeated `commit` or `rollback`,
returns `error.TransactionClosed`.

The caller owns finalization and must call exactly one terminal method:
`transaction.commit()` or `transaction.rollback()`. Both consume the handle;
repeated finalization or mutation after finalization returns
`error.TransactionClosed`. Operation errors and commit failures roll back and
consume the transaction. A transaction cannot be held across asynchronous or
JavaScript awaits, and the store must be finalized before `Store.close()`.
The standalone package creates and owns its package-local `outbox` schema;
this is not atomic with any application database.

`getOutboxEvent` returns an owned copy for hosts that need to inspect a
committed event; release it with `OutboxRecord.deinit()`. The read API keeps
SQLite details inside `kvstore`, so adapters can verify durable outbox state
without receiving a database handle.

Each stored row has a durable `u64` version. A new row starts at version 1;
each successful `putRaw`, `deleteRaw` of an existing row, CAS replacement, or
increment advances that row once. `version` (also exported as `getVersion`)
returns the current version or `null` for a missing key. `compareAndSwap` takes
an expected version and returns `true` only when it replaced an existing row;
a stale or missing key returns `false` without changing anything.

`increment(key, amount)` is an atomic signed 64-bit counter operation. A
missing key starts at zero, so its result is `amount`; non-counter values are
rejected with `error.InvalidCounter`, and signed overflow with
`error.CounterOverflow`. The nullable SQLite `counter` column is authoritative
and `getRaw` returns its value as an 8-byte big-endian signed integer,
preserving the arbitrary-byte value contract for ordinary `putRaw` values.

`BatchOperation` supports `put`, `delete`, `increment`, and
`compare_and_swap`. `applyBatch` (also exported as `batch`) runs the borrowed
operation slices synchronously inside one `BEGIN IMMEDIATE` transaction. A
CAS mismatch returns `error.CasMismatch` and rolls back all earlier operations;
all other validation, counter, bind, and SQLite errors do the same. Inputs are
borrowed only for the duration of the call and are never retained.

## Expiry and scans

`putWithExpiry(key, value, expires_at_ms)` stores an absolute Unix expiration
time in milliseconds; `null` means no expiry. `getRaw`, `exists`, and `version`
use the current wall clock, while `getAt`, `existsAt`, and `versionAt` accept an
explicit observation time. An expiration at or before the observation time is
invisible. Replacing an expired row with `putRaw` or `putWithExpiry` makes it live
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
host-owned completion queue. For a reusable host-neutral queue, initialize
`CompletionQueue` on the host-loop thread with a fixed capacity and pass
`CompletionQueue.post` plus `&queue` to `AsyncStore.init`:

```zig
var completions = try async_kvstore.CompletionQueue.init(allocator, 16);
defer completions.deinit();
var store = try async_kvstore.AsyncStore.init(
    allocator, path, migrations,
    async_kvstore.CompletionQueue.post, &completions, 16,
);
defer store.deinit();
```

The host-loop callback calls `completions.drain()` on the same owner thread;
`post` only enqueues and never invokes application callbacks. A successful
post transfers the `Completion` to the queue. A full or closed queue returns
`false` without retaining it, so `AsyncStore` records it for
`store.drainDropped()` on the owner thread. During shutdown, stop the store,
drain accepted completions, drain dropped completions, join/deinitialize the
store, and only then deinitialize the completion queue. Keep both objects
alive until all accepted completions have been delivered; queue deinitialization
releases any accepted completions that remain undrained.

## QuickJS integration

The root-level [`quickjs`](../quickjs/README.md) package owns the reusable
QuickJS-ng FFI, C shim, runtime/value lifecycle helpers, and the concrete
capability and storage adapter. It consumes the public `kvstore` and
`kvstore_async` modules through a local `../kvstore` package dependency. The
core package has no QuickJS dependency, source path, option, or test target;
`cd kvstore && zig build test` always runs only core and async tests. Hosts
using QuickJS must run the standalone package and release adapter
values/completions before releasing its runtime owner.

The standalone QuickJS package also exposes `TransactionRuntime`, a
host-authorized synchronous wrapper around this public `Store` transaction.
It binds a capability and one fixed destination, validates event identity,
type, aggregate, payload, count, and byte limits, and exposes no SQL or
SQLite handle. Its `put`, `delete`, `enqueue`, `commit`, and `rollback`
operations are synchronous; callers must not hold the transaction across a
JavaScript `await`. The wrapper copies strings and `Uint8Array` payloads and
rolls back active work when closed or deinitialized.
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

### QuickJS integration example

The checked-in [`examples/storage.js`](../quickjs/examples/storage.js) script demonstrates
the capability-scoped collection API with awaited `put`, `get`, `scan`, and
`delete` calls. A Zig host supplies the collection and a copied `console.log`
sink, then pumps storage completions and QuickJS jobs until the script settles.
Run the executable integration test with:

```sh
cd ../quickjs
zig build quickjs-example-test
```

The test asserts this deterministic transcript (the scan key is the JSON form
of the returned `Uint8Array`):

```text
profile {"name":"Ada","active":true}
missing null
scan [{"key":{"0":112,"1":114,"2":111,"3":102,"4":105,"5":108,"6":101},"value":{"name":"Ada","active":true}}]
deleted true
after-delete null
undefined undefined
```

## Recovery and performance validation

The package has separate validation commands for the durability boundary and
the single-writer performance characteristic:

```sh
cd kvstore
zig build recovery-test --global-cache-dir /tmp/tagline-kvstore-recovery --summary all
zig build bench --global-cache-dir /tmp/tagline-kvstore-bench --summary all
# Optional reproducibility controls:
zig build bench -- --iterations 2000 --warmup 100
```

`recovery-test` starts a child process against an isolated database, commits a
row and an atomic counter, begins a second transaction, then terminates the
child before `Store.close`. The parent reopens the same file and verifies WAL
replay, exact committed versions/counters, invisibility of the incomplete row,
`wal_checkpoint(TRUNCATE)`, and removal of `-wal`/`-shm` sidecars. It also
verifies that a failed migration leaves the database reopenable. This is a
controlled process-termination test of SQLite WAL recovery; it does not claim
recovery from arbitrary filesystem corruption, power loss, or hardware failure.

The benchmark uses the public synchronous API with one writer. It runs empty,
binary (5-byte), representative (22-byte), and transactional (two puts in one
`applyBatch`) workloads. `--iterations N` and `--warmup N` select the measured
and warm-up counts; defaults are 2,000 and 100. Each workload reports one
monotonic-clock sample per operation and includes its payload size, sample
count, throughput, and p50/p95/p99 latency. One measured default run on
2026-11-10 used Zig 0.16.0 on Darwin arm64 in Debug mode and reported:

```text
benchmark=kvstore compiler=0.16.0 os=macos arch=aarch64 build=Debug date=2026-11-10 iterations=2000 warmup=100
workload=empty payload_bytes=0 transactional=false samples=2000 throughput_ops_per_sec=9909.58 p50_ns=95000 p95_ns=127000 p99_ns=180000
workload=binary payload_bytes=5 transactional=false samples=2000 throughput_ops_per_sec=10445.34 p50_ns=91000 p95_ns=120000 p99_ns=149000
workload=representative payload_bytes=22 transactional=false samples=2000 throughput_ops_per_sec=10537.85 p50_ns=89000 p95_ns=122000 p99_ns=183000
workload=transactional payload_bytes=22 transactional=true samples=2000 throughput_ops_per_sec=10399.28 p50_ns=91000 p95_ns=121000 p99_ns=146000
```

The recovery executable also injects migration and ordinary transaction commit
failures, and uses CAS failure in an atomic batch, proving that failed work is
rolled back before a reopen. The async suite injects a failure immediately
after dequeue and verifies terminal admission shutdown, request cleanup, and
an error completion; it also covers worker startup failure, queue shutdown,
rejected host posts, allocation failure, and queued or in-flight completion
cleanup (see the corresponding tests in `src/async_test.zig`). These hooks are
deterministic test seams; normal callers use `Store.open` and the standard
async initializer without fault injection.

The values are machine- and build-environment-specific evidence, not an SLO or
a performance threshold. Rerun `bench` under comparable compiler, build mode,
hardware, and workload conditions before comparing changes or considering read
pools or another backend.
