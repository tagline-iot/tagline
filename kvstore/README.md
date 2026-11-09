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
