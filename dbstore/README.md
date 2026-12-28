# dbstore

The database layer of tagline. It owns the vendored SQLite amalgamation build
and its C API, and is the only code that calls SQLite: `kvstore`, the LNS
storage and the application use its wrappers, the way everything uses libuv
through `uv`.

```sh
cd dbstore
zig build test
```

The package exports:

- the `sqlite3` static library, for executables to link;
- the `dbstore` module (the translated SQLite header is private to it, and
  `Connection.handle` and `Statement.handle` point to opaque types, so no
  SQLite C type leaks out):
  - `Connection` and `Statement`: allocation-free wrappers. Binds and steps
    are checked and map SQLite result codes to `Error`
    (`Busy`, `Constraint`, `Corrupt`, `Sqlite`). `Connection.open` can also
    return `CantOpen`.
  - `Connection.same` (are two values one connection),
    `Connection.inTransaction`, and `Connection.setProgressHandler`, a step
    budget that can interrupt a long statement.
  - `ResultCode`: SQLite's primary result codes, with their names.
  - `Connection.applyDurability`: WAL, `synchronous=FULL`, foreign keys, and a
    5-second busy timeout by default.
  - `Db`, `Transaction`, and `create`/`createWithOptions`: the lockable
    handle application repositories receive, with a commit fault hook for
    failure tests. Pass `Options.on_exec_error` to log failed statements.
    `Db.connection` lends its `Connection` to lib-level adapters such as
    `kvstore`.

When a caller needs more of SQLite, add a wrapper here; do not make the C
API public.

The package has no application, logging, or protocol dependencies.
