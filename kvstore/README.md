# zig-kvstore

This is the standalone synchronous SQLite core package from ADR-002. Its
public entry point is `src/root.zig`, exported by the package module as
`kvstore`.

Run the isolated scaffold check with:

```sh
cd kvstore
zig build test
```

The package deliberately has no host-runtime, application, or protocol
dependencies. SQLite is compiled from the package's declared amalgamation
dependency; storage lifecycle and operations are added in later slices.
