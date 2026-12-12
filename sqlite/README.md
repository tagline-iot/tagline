# sqlite

The shared SQLite layer for tagline. It owns the vendored SQLite amalgamation
build and the one Zig binding that `kvstore` and the application use.

```sh
cd sqlite
zig build test
```

The package exports:

- the `sqlite3` static library and the `sqlite3_c` translated header;
- the `sqlite` module:
  - `Connection` and `Statement`: allocation-free wrappers. Binds and steps
    are checked and map SQLite result codes to `Error`
    (`Busy`, `Constraint`, `Corrupt`, `Sqlite`). `Connection.open` can also
    return `CantOpen`.
  - `Connection.applyDurability`: WAL, `synchronous=FULL`, foreign keys, and a
    5-second busy timeout by default.
  - `Db`, `Transaction`, and `create`/`createWithOptions`: the lockable
    handle application repositories receive, with a commit fault hook for
    failure tests. Pass `Options.on_exec_error` to log failed statements.

The package has no application, logging, or protocol dependencies.
