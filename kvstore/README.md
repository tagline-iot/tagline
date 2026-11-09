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

The package deliberately has no host-runtime, application, or protocol
dependencies. SQLite is compiled from the package's declared amalgamation
dependency; key/value operations are added in later slices.
