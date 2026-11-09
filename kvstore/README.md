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
