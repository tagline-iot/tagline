# Standalone QuickJS FFI module

`quickjs/src/root.zig` is the reusable QuickJS-ng boundary for Zig hosts. It
owns the single translated `quickjs.h` API, the C value/sentinel shim,
byte-copy/string-conversion helpers, and the storage-neutral `OwnedRuntime`
and `RootedValue` lifecycle helpers. It has no SQLite or `kvstore` imports.

The `kvstore` package's `src/quickjs.zig` module is an adapter layered on top
of this module. It owns capabilities, tenant and collection scoping, quotas,
storage encoding, and `AsyncStore` completion/lifecycle policy.

The host must keep the QuickJS context alive while the adapter delivers or
cancels accepted completions. `OwnedRuntime.deinit` releases its context
before its runtime and is idempotent; `RootedValue.deinit` is idempotent too.
The normal shutdown order is: close the adapter, deliver or cancel accepted
completions on the owner thread, drain dropped completions, join/deinitialize
`AsyncStore`, deinitialize the QuickJS adapter, and only then deinitialize
the standalone runtime owner.

Run the standalone FFI compile/runtime check from `kvstore` with:

```sh
zig build quickjs-ffi-test
```
