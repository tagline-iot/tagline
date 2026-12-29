# PORTING.md: OCaml LNS → tagline (Zig)

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md)

<details>
<summary>On this page</summary>

- [1 · Decisions](#1--decisions)
- [2 · Layout and import paths](#2--layout-and-import-paths)
- [3 · Merge list (existing tagline code the port absorbs)](#3--merge-list-existing-tagline-code-the-port-absorbs)
- [4 · Library replacements (concrete)](#4--library-replacements-concrete)
- [5 · Concurrency model](#5--concurrency-model)
- [6 · Memory and allocators](#6--memory-and-allocators)
- [7 · Errors and logging](#7--errors-and-logging)
- [8 · Byte-exact output helpers (one place each)](#8--byte-exact-output-helpers-one-place-each)
- [9 · Tests and oracles](#9--tests-and-oracles)
- [10 · Explicit divergences](#10--explicit-divergences)
- [11 · Running it](#11--running-it)

</details>
<!-- docs-nav:end -->

**Status:** Accepted with [ADR-0017](../adr/0017-lns-zig-rewrite-from-the-ocaml-implementation.md) (the OCaml LNS is the reference)
**Date:** 2026-12-16
**Method:** the `zig-rewrite` skill (`~/Code/manhattan/zig-rewrite`). Read its `SKILL.md`, then `references/semantic-gotchas.md` and `references/eio-to-libuv.md`. This file is the target-specific rulebook those references defer to. Where this file and a reference disagree, **this file wins**.

| | |
|---|---|
| Source (the spec; never edit it) | `~/Code/manhattan/tagline-lns/tagline-lns` @ `0423ce26c1b9` |
| Target | this repository, Zig 0.17.1 |
| File map | [`MODULES.tsv`](MODULES.tsv), generated, never hand-edited (regeneration command in §11) |
| Ownership | `LIFETIMES.tsv` (written by phase 0) |
| Gates | [`GATES.tsv`](GATES.tsv) (phase 2, append-only) |

---

## 1 · Decisions

Change any of these here, **before** phase 1, and nowhere else. A decision
marked **(confirmed YYYY-MM-DD)** was agreed with the project owner; the
others are proposals the port proceeds on.

| # | Decision | Why |
|---|---|---|
| D1 | `lib/eio_actor` → **new** `src/lib/actor/`, single-threaded on the libuv loop, built on the `async` package. It replaced an earlier ZeroMQ actor, one thread per actor, at the same path | The OCaml semantics are single-domain fibers, bounded mailboxes, `ask` with mono-clock timeouts and a supervisor tested under `Eio_mock.Clock`. Thread-per-actor would change ordering and make the tests nondeterministic |
| D2 | **(confirmed 2026-12-17)** One CLI: `tagline lns <cmd>` and `tagline lorawan <cmd>`, dispatched in `src/main.zig` on `argv[1]` before the existing server start. `bin/lns_join` → executable `tagline-lns-join`, `bin/lns_launcher` → `tagline-lns-launcher` | The oracles take the CLI path as argv, so `CLI=zig-out/bin/tagline` works unchanged. AppKey isolation requires the join service to be a separate process |
| D3 | **(confirmed 2026-12-17)** The LNS keeps **its own SQLite files**, schema and migrations (ported from `lns_store/schema.ml` and `lns_join`), opened through the `dbstore` package. tagline's `app/migrations.zig` and app DB are not used | Rollback: a database written by the OCaml build must open in the Zig build and vice versa (ADR-0017 cutover). The differential tests check this |
| D4 | The OCaml code is **authoritative** where it overlaps `lorawan/src/{binary,frame,crypto,cmac,join,eui}.zig`. Those files keep working and become re-exports of the ported modules once their callers move (§3) | The OCaml codec is the tested one (golden spec vectors, tolerant MAC parsing per ADR-0014) |
| D5 | **(confirmed 2026-12-17)** **ReleaseSafe** for the whole `tagline` binary (it carries the LNS subcommands, D2) and for any LNS helper binary | parsers handle untrusted bytes, and bounds checks must stay on |
| D6 | **(confirmed 2026-12-17)** Basic Station mutual TLS: extend the `lw_uv` OpenSSL shim (`uv/src/cshim/lw_uv.{h,c}`) with client-certificate verification and a pinned CA, in tier 4 under `src/lib/tcp/`. Never write TLS or WebSocket protocol code by hand | ADR-0012 / 0019 in the source |
| D7 | Thrift: port `lib/thrift_idl` and `tools/thrift_gen` (emitting **Zig**) by tier 1. The `kind=generated` rows are produced at build time by a `build.zig` run step from `vendor/tagline-idl/` (copied verbatim from the source, with `THRIFT_VERSION` kept) | Never hand-translate generated code |
| D8 | `ppx_wiretype` (the ppxlib rewriter) is **not ported**. `src/lib/wiretype/derive.zig` implements the same derivation with comptime reflection, and `test/ppx_wiretype` is ported against it | The ppx has no Zig counterpart, so a comptime implementation is the faithful translation |

## 2 · Layout and import paths

`MODULES.tsv` is authoritative. In summary:

| OCaml library | Zig root (import this) | Zig dir |
|---|---|---|
| `lorawan_codec` | `lorawan/src/codec.zig` | `lorawan/src/codec/` |
| `lorawan_crypto` | `lorawan/src/crypto.zig` (**merge**: exists, §3) | `lorawan/src/crypto/` |
| `lorawan_region` | `lorawan/src/region.zig` | `…/region/` |
| `gateway_core` | `lorawan/src/gateway_core.zig` | `…/gateway_core/` |
| `basic_station` | `lorawan/src/basic_station.zig` | `…/basic_station/` |
| `lorawan` (GWMP, UDP session and listener) | `lorawan/src/gwmp/*.zig`; the listener is `src/lib/gwmp/udp_listener.zig`, because it does I/O | `…/gwmp/` |
| `thrift_wire` / `thrift_idl` / `thrift_eio` | `src/lib/thrift/{wire,idl,transport}.zig` | `src/lib/thrift/…` |
| `wiretype` / `ppx_wiretype_runtime` | `src/lib/wiretype.zig` / `src/lib/wiretype/derive.zig` | `src/lib/wiretype/` |
| `observability` (+ `export`, `logs`) | `src/lib/observability.zig` | `src/lib/observability/` |
| `storage` | `src/lib/db/lns_storage.zig` | thin layer over the `dbstore` package (§3) |
| `eio_actor` | `src/lib/actor.zig` | `src/lib/actor/` |
| `lns_domain`, `lns_store`, `lns_join`, `lns_join_client`, `lns_rpc`, `lns_runtime`, `lns_launcher`, `basic_station_server`, `admin_idl` | `src/app/lns/<name>.zig` | `src/app/lns/<name>/` |
| `bin/lns`, `bin/lns-basic`, `bin/lns_join`, `bin/lns_launcher`, `bin/cli.ml` | `src/app/lns/{cli,listeners,lorawan_cli,join_main,launcher_main}`, `src/app/lns/lns_cli.zig` | |
| `tools/thrift_gen` | `src/tools/thrift_gen/` (a build-time executable) | |
| `thrift_wire` `Rpc.dispatch` / `Router` | dispatchers return `anyerror![]u8`: an error is the OCaml exception reaching the transport (`error.Canceled` propagates, anything else answers `INTERNAL_ERROR`); `invoke` is split into `encodeCall` + `decodeReply` for asynchronous clients | no exceptions; libuv clients cannot block | `thrift_eio *`, `thrift_gen *` |
| `thrift_eio` → `thrift/transport.zig` | `uv.Stream`/`uv.Tcp` state machines instead of flows and fibers; each connection buffers its own inbox (prefix checked before payload is kept; reading pauses during a request); dispatch is asynchronous (`Call` completed by `reply`/`fail`, Eio cancellation → `Call.cancel` hooks, `Dispatch.fromSync` for generated dispatchers); timeouts on `async.Clock`; `serve` → `Server.start` + `stop` (drain) / `cancel`, with `on_ended`/`failure` when a handler propagates cancellation; `Client.call` takes an `Exchange` with a callback, calls queue FIFO; the listener unlinks its socket on close; TCP/TLS listeners stay with `lns_rpc` | handlers wait (`event_service` long-poll, `lns_store` workers) and a blocking client would deadlock the loop | `thrift_eio rpc layout`, `thrift_eio unix`, `thrift_eio connection bound` |
| `test/thrift_eio` `test_connection_bound` | real Unix sockets + `MockClock` instead of `Eio_mock.Net`; the bound is observed through `Server.accepted` (libuv defers `uv_accept`) | no mock network in libuv | `thrift_eio connection bound` |
| `test/thrift_gen/interop_server` | `zig build thrift-interop`; serves on the default libuv loop; usage errors exit 2. `python_interop.sh` needs Apache `thrift` for Python (not installed): checked instead by a byte-for-byte differential against the OCaml `interop_server.exe` (`--golden` and 14 raw RPC exchanges, including the protocol-error closes) | — | manual differential |
| `observability_export` `Exporter.run` (ported, then removed on 2026-12-26 as unused; see git history) | `Exporter.start` + `stop(on_stopped)` + `destroy` on the run queue and an `async.Clock`; the worker fiber is a state machine; `send` → a `Sender` completing a `Request` (the export deadline fires `Request.cancel`); `Logs` source → a `Log` sink (default logger scope `lns.telemetry`); records are owned copies (allocation failure drops with `queue_full`); records of a batch still unsent at the shutdown deadline count as `deadline` drops (OCaml loses them uncounted); no raising-body path | no fibers or exceptions | `export *` |
| `observability_export` `Otlp_config` / `Otlp_http` (ported, then removed on 2026-12-26 as unused; see git history) | `Ipaddr` → a local `Address` parser (strict IPv4, lenient IPv6 digits, cases captured from the OCaml switch); `send ~net` → `otlp_http.start` on libuv TCP with a callback and `core.Cancel`; `OtlpSender` adapts it to the exporter | no Ipaddr/Eio | `export endpoint*`, `otlp http *` |
| `test/observability_export` (ported, then removed on 2026-12-26 as unused; see git history) | fixed seeds use `std.Random.DefaultPrng` (model and sampling checks are statistical); the cohttp collector is a blocking-socket HTTP collector on a thread; the burst runs without draining the queue (the OCaml build has no batch in flight then, checked by an instrumented copy); added `Ipaddr`, status-line, cancellation and end-to-end exporter tests | — | `export *`, `otlp http *` |
| `basic_station` | decoders take an arena and explicit `Limits` (`?limits` → `default_limits`); EUIs are `u64` bit patterns; `router_config`/`dnmsg` hold their encoded JSON (`deinit`) instead of a Yojson tree, written directly in `Yojson.Safe.to_string ~std:true` bytes (checked byte-for-byte against the OCaml build); `updf_to_phy_payload` writes into a caller buffer | no Yojson tree, no exceptions | `basic station *` |
| `gateway_core` | optional arguments → `Station.DnmsgOptions`/`ClassA`; `to_uplink` copies the payload into an arena; `u8` MHdr / `u16` DevNonce / `u32` Freq make those range checks type-level | — | `gateway core *` |
| `test/gateway_core` | only the Station half for now; `udp_to_uplink`/`udp_to_txpk` wait for `lorawan` (tier 3) | dependency | `gateway core *` |
| `admin_idl` | `vendor/tagline-idl/` copied verbatim (D7); `build.zig` runs `thrift_gen zig` on `orchestrator.thrift` and attaches it as `admin_idl_orchestrator`; `src/app/lns/admin_idl.zig` instantiates it | — | `admin idl *` |
| `lorawan_region` | labelled `time_on_air_us` arguments → `Airtime.Options`; `?fopts_length`/`?downlink_hz` → explicit arguments; `beacon_layout` → `[3]i64` | — | `airtime acceptance`, `eu868 *` |
| `lorawan` `Gwmp` | `Gateway_eui.t` → `[8]u8`; `Token.t` → `u16`; decoded JSON borrows from the datagram; `encode` allocates, `write` streams | — | `gwmp *` |
| `lorawan` `Gwmp_json` | decoders take an arena; field paths are built only on error; `Invalid_json` carries "syntax error" and nesting past `yojson.max_depth` is `invalid_json`; a local base64 decoder matches `Base64.decode ~pad:false` (unused trailing bits ignored, checked against OCaml); `txpk` optional arguments → `TxpkOptions` | no Yojson message text | `gwmp json *` |
| `lorawan` `Udp_uplink` | `to_txpk` optional arguments → `TxpkOptions` and an arena for JSON error strings | — | `gateway core udp *` |
| `lorawan` `Udp_session` | **mutable** `Session` (`clone` where OCaml reuses a value); both tables are preallocated to `max_gateways`, so `handle`/`downlink` never allocate; `replies` (at most one ack) → `Step.reply`; `downlink` encodes into a caller buffer | persistent maps would allocate per datagram | `udp session *` |
| `lorawan` `Gateway_snapshot` / `Sd_daemon` | `decode` allocates only the entry list (`boot_id` borrows); `listen_fds` writes into a `[64]ListenFd` buffer; `message` is a union rendered by `render`; `Abstract` keeps the name and `sunPath` adds the NUL | — | `gateway snapshot *`, `sd daemon *` |
| `lorawan` `Udp_listener` | libuv: `create`/`ofSocket` take the loop, `RunQueue` and `Clock`; `run` starts receiving, cancelling it is `stop`; `Cancel.protect` is implicit (a receive callback runs to completion); `ofSocket` adopts a `dup` of the fd (`uv_udp_open` closes what it adopts) and takes over `session` only on success; queued uplinks own their JSON; replies use `uv_udp_try_send`, queueing on `EAGAIN`. `src/lib/uv.zig`/`src/lib/udp/` gained `bind`, `open` and `trySend` | no Eio | `udp listener *` (one backend; handover with 6000 datagrams) |
| tests `test/<x>/…` | `<dir of x>/test/…`, registered in `src/test_root.zig` | |

Cross-module references import the **root** (`@import("lorawan").codec.PhyPayload`), never a sibling library's internal file. An OCaml reference `Lns_domain.Dev_eui.t` becomes `domain.DevEui` (the type `t` of module `Dev_eui` takes the module's name in TitleCase).

The layering rule from `AGENTS.md` still applies: `src/lib` holds protocol codecs and infrastructure with no LNS policy, and `src/app/lns` holds policy. A `src/lib` file never imports `src/app`.

## 3 · Merge list (existing tagline code the port absorbs)

| existing | absorbs | rule |
|---|---|---|
| `lorawan/src/crypto.zig` (+ `cmac.zig`, `join.zig`) | `lorawan_crypto` (`cmac`, `join`, `key`, `mic`, `payload`, `ping_slot`) | `crypto.zig` becomes the library root: it keeps its current `pub` functions (callers: `lorawan/src/test/codec_crypto_test.zig`), which delegate to the ported modules, and it re-exports the OCaml surface. No second AES-CMAC |
| `lorawan/src/{binary,frame,eui}.zig` | `lorawan_codec` | the port lives in `codec/`. The old files become thin re-exports or adapters once their tests pass against the ported codec. Delete them only when they have no callers |
| `dbstore` package, `src/lib/db.zig` | `storage` (`Db`: private paths, WAL, migrations, transactions) | port only what the package lacks (private file mode, migration runner semantics) into `src/lib/db/lns_storage/`. Never open SQLite through another binding |
| `src/lib/logger.zig` | `logs` usage, `observability_logs` | log through `logger`, with scope = the OCaml `Logs.Src` name. Keep "no payload above debug" and "no key bytes ever" |
| `uv` package, `src/lib/udp/`, `src/lib/tcp/` | Eio net usage | extend these wrappers (Unix-domain pipes, `uv_udp_open` for inherited fds, `uv_signal_t`) rather than calling `uv_*` from `src/app/lns` |
| `src/lib/http/`, streams WebSocket | `cohttp-eio`, `websocket` (Basic Station server, metrics server, OTLP HTTP) | reuse them. Extend `lib/http` for anything missing (for example an HTTP client for OTLP) |
| `async/src/root.zig`, the `async` package (copied from the zig-rewrite templates) | every Eio primitive | the only Promise/Stream/Condition/Semaphore/Cancel/Clock implementation |

## 4 · Library replacements (concrete)

| OCaml | tagline |
|---|---|
| `eio`, `eio_main`, `eio.unix` | the `uv` package, with the `async` package (per `eio-to-libuv.md`) |
| `eio.mock` | `async.MockClock` + driving the `RunQueue` by hand |
| `mirage-crypto`, `digestif` | `std.crypto` (`core.aes`, `auth.cmac`, `hash.sha2`, `auth.hmac`) |
| `eqaf` | `std.crypto.timing_safe.eql` |
| `kdf.pbkdf` | `std.crypto.pwhash.pbkdf2`, run via `uv_queue_work` with `Semaphore(max_parallel)` (`lns_rpc/derivation.ml`) |
| `mirage-crypto-rng` | `std.crypto.random` |
| `yojson` | `std.json` to parse, plus `compat/src/yojson.zig` to write wherever text is compared |
| `angstrom` | hand-written parsers, ported test for test |
| `base64` | `std.base64` (check `~pad` per call site) |
| `cmdliner` | the `argv` package (`argv/src/root.zig`, `@import("argv")`): one argv parser for `tagline` and `tagline-lns-join`, exit codes 0 / 1 / **124 (usage)** / 125 (internal), help and error wording identical |
| `mtime`, `ptime` | `async.Clock` (monotonic) + an injected wall clock |
| `ipaddr`, `uri`, `domain-name` | `std.Io.net` address parsing, or small ported parsers with their OCaml tests |
| `sqlite3` | the `dbstore` package (D3) |
| `tls`, `tls-eio`, `x509` | the `lw_uv` OpenSSL shim (D6) |
| `unix` (fd passing, flock, `sd_notify`, socket activation) | `std.posix`, in `src/app/lns/{lorawan_cli,launcher_main}/` only (the source's "Unix code stays in bin/" rule) |

## 5 · Concurrency model

- **One libuv loop thread** per process runs every ported fiber (`uv.runtime.Runtime`). Every Eio switch and fiber of the OCaml main domain lives there.
- **Storage domain** (`lns_store/service.ml`: `Domain_manager.run` with deadline and normal queues) → one `std.Thread` that owns the store's SQLite connection, with a `uv_mutex_t`-protected job queue of the **same capacities and priority order**. Completions go back through `uv_async_send` → RunQueue.
- **PBKDF2 derivation** (`lns_rpc/derivation.ml`) → `uv_queue_work`, bounded by `Semaphore(max_parallel)`.
- **Join service** stays a separate process, reached over the Unix-socket Thrift transport (`thrift/transport.zig` on `uv.Stream`).
- Every `Eio.Time.Mono` use is a `Clock` passed in. Tests use `MockClock`.
- `Eio.Cancel.Cancelled` → `error.Canceled`, which is never swallowed. The actor runtime reports it as `Cancelled`, not as a failure (the source's `AGENTS.md` actor rules).

## 6 · Memory and allocators

- `main` uses `std.heap.DebugAllocator`, as tagline does today, and leaks fail CI.
- Per-request arenas: one per GWMP datagram, per RPC call, per join request and per Station message (`ARENA_REQUEST`). Per-connection arenas for RPC and Station connections (`ARENA_CONN`).
- Actor and session state is `OWNED` by the actor struct and reloaded from SQLite after restart (the "actor state is a cache" rule).
- Fixed-size identifiers are values: `DevEui`/`JoinEui`/`GatewayEui` `[8]u8`, `DevAddr` `u32`, keys `[16]u8` (`+SECRET`), MIC `[4]u8`.
- Tests use `std.testing.allocator` only.

## 7 · Errors and logging

- Each library declares its error set at its root. OCaml `result` types whose `Error` carries data that callers, RPC replies or tests read → `Result(T, E)` (`compat/src/result.zig`, `union(enum) { ok, err }`). Otherwise use a Zig error union.
- Out of memory is always a Zig error next to the domain result: `Allocator.Error!Result(T, E)`.
- Recursive or cursor-style decoders (`let*` chains over one reader) use the **diagnostic pattern**: `error.Decode` plus the typed error stored on the cursor (`thrift/wire.zig` `Reader.failure`). The rule is one failure per cursor, then discard it.
- A documented `Invalid_argument` on configuration input → `error.InvalidArgument`. On a range a Zig type can express (`u3` periodicity, `i8` byte, `u16` DevNonce) → the type. On a caller bug that cannot be typed (an out-of-bounds offset) → `@panic` with the OCaml message.
- OCaml polymorphic `=` in tests → `compat/equal.zig` `eql` (structural; honours a type's own `eql`).
- OCaml `Buffer.t` → `compat/buffer.zig` (owns its bytes; appends return `error.OutOfMemory`).
- Records/strings decoded from input **borrow** the input (BORROW_PARAM) unless the OCaml value outlives it. Say so in the module doc. ASTs with lists take a caller arena (ARENA_REQUEST).
- Lists bounded by the wire (at most one item per input byte, ≤255) → a fixed-capacity array (`MacCommand.CommandList`) instead of an allocator.
- Each ported file ends with a `// PORT STATUS` block: source, todos, confidence, notes.
- RPC error mapping (`lns_rpc/api_error.ml`) is ported exactly. Thrift exception IDs and messages are wire contract.
- **No key bytes** in logs, errors, events, formatting or RPC replies, except the session keys in the internal join reply. `+SECRET` values are `secureZero`d before free.

## 8 · Byte-exact output helpers (one place each)

`compat/src/`:

- `yojson.zig`: compact writer matching `Yojson.Safe.to_string` (key order as inserted, escaping, float format)
- `fmt.zig`: `string_of_float`, `%F`, `%g`, `%S` escaping, `Int64` unsigned printing
- `parse.zig`: `int_of_string_opt`, `float_of_string_opt`, `%S` quoting
- `ipaddr.zig`: `Ipaddr.with_port_of_string` and `to_string` (the opam `ipaddr` pinned by the source)

Every ported `Printf`/`Format`/Yojson output that reaches stdout, stderr, logs, files or the wire goes through these. Each helper is tested against strings captured from the OCaml binary.

## 9 · Tests and oracles

- Every OCaml test case → a Zig `test` with the **same name**, inputs and expected values. `test/<x>/foo_test.ml` → `<dir of x>/test/foo_test.zig`, imported from `src/test_root.zig`.
- **Oracles** (`kind=oracle` in `MODULES.tsv`) run **unchanged** from the source tree with Zig binaries, for example:
  `python3 ../tagline-lns/tagline-lns/test/lns/serve_cli.py zig-out/bin/tagline zig-out/bin/tagline-lns-join <source Makefile> zig-out/bin/tagline-lns-fixture`
- **Retired for startup checks (2026-12-28):** `serve_cli.py`, `udp_cli.py` and `green_blue_cli.py` matched the OCaml startup lines of `lns serve`, `lorawan serve` and `tagline-lns-join`, which the Zig binaries no longer print (§10). Startup is covered here by `src/app/lns/test/startup_test.zig`, which runs the binaries and checks their `listener_started`, `listener_failed`, `startup_failed` and related log events and exit codes. The rest of those oracles still describe the intended behaviour, but they no longer pass unchanged.
- The vendored IDL vectors (`vendor/tagline-idl/wiretype/vectors/*.json`) are shared test data. Copy them, never regenerate them.
- Differential: the source build stays buildable (`opam exec -- dune build`) for side-by-side runs.

## 10 · Explicit divergences

Each intentional difference from the OCaml gets a row, a reason and a test.

| where | divergence | reason | test |
|---|---|---|---|
| all fixed-seed property tests | `std.Random.DefaultPrng` instead of OCaml `Random.State`; same seed constant, different sequence | OCaml's generator is not reproducible outside OCaml; the property is kept, not the exact inputs | every `test_random`/`test_round_trips`/`test_fuzz` |
| `lorawan/crypto/ping_slot.zig` | `periodicity: u3` instead of `int` + `Invalid_argument` | range is a type | `ping slot offsets` |
| `lorawan/crypto/payload.zig` | writes into a caller buffer `out` (may alias the input) | no allocation on the radio path | `test_vectors`, `test_limits` |
| `lorawan/crypto/key.zig` | `wipe` (secureZero) and a redacting `format` added | `+SECRET` rule (§7) | — |
| `lorawan/codec/phy_payload.zig` | DevNonce/NetID/RJcount typed `u16`/`u24` (OCaml checked `int` ranges in `make`); slices borrow `raw`; `encode` into `*[255]u8` | range is a type; no allocation | `test_validation` |
| `lorawan/codec/mac_command.zig` | bounded-int modules → Zig int types + `ofInt`; lists → `CommandList`; encode into caller slice (≥ 6 bytes per command) | range is a type; ≤255 commands | `test_bounds` |
| `thrift/wire.zig` | `writeByte`/`writeI16`/field header take `i8`/`i16`; `Frame.Step.frame.payload` borrows the decoder until the next `feed`; `Rpc` closures → `Dispatch`/`Handler` structs, `method_` → `decodeArgs`, the deferred reply writer → a body buffer the handler fills | no closures in Zig; zero-copy framing | `test_frames`; Rpc via the `lns_rpc` port |
| `db/lns_storage/db.zig` | built on the shared `dbstore` package: `SQLiteDb` connection, `Statement`, `Transaction` (no direct `sqlite3_*` calls, like `kvstore`); keeps only the private-path checks, WAL check, `user_version` migrations and diagnostics; `open` takes an allocator; `sql()` exposes the package `Db` to repositories; `query` args are bound without copying and must outlive `Rows`; `Unix` stat/open/chmod → libc (`statx` on Linux, `Db.Info`); `Error` messages inline `[240]u8`; `protect` maps any Zig error to `Storage (@errorName)` | AGENTS.md: one SQLite layer for app, kvstore and LNS; no exceptions; no allocation in error paths | `storage db` |
| `compat/yojson.zig` | `Yojson.Safe` subset: same accepted language and compact output, but error texts differ and nesting > 4096 is a syntax error (OCaml: `Stack_overflow`) | bounded stack | goldens captured from yojson 3.0.0 |
| `compat/fmt.zig` | `%.Ng` reimplemented with exact big-int digits (glibc half-even) | Zig `{e}` is shortest-round-trip, not `%g` | goldens captured from OCaml printf |
| `app/lns/launcher/*` (ported, then removed on 2026-12-26 as unused; see git history) | decoders take an arena; encoders return caller-owned bytes; `Lines.create` → `Lines.init(gpa, n)`/`deinit`; `Socket_handoff` encode/decode into caller buffers; `Invalid_argument` → `error.InvalidArgument` | no GC | `launcher protocol`, `launcher windows codecs` |
| `observability.zig` | closures → `Observer{ctx, vtable}`, `Combined`, `MetricsObserver`, `Memory` (owned link copies; entries dropped on OOM); `with_span` callback `f(ctx, child)` returns `Result` or `E!Result` (Zig error = `Raised`, propagated); `random_bytes n` fills a buffer | no closures/exceptions | `observability *`; `json` → with observability_logs, `fibers` → with actor |
| `observability/trace_context.zig` | IDs are fixed hex arrays; `root`/`child` take `[16]u8`/`[8]u8` (length `Invalid_argument` is a type); tracestate borrows input | no allocation | `trace context *` |
| `observability/metrics.zig` | `init(gpa)`/`deinit`; updates return `Allocator.Error`; render sorts series (Hashtbl order unspecified) | deterministic output | `metrics *` |
| `wiretype/*` | errors are `{kind, location/path/pointer}` structs; schema, decode and encode results live in a caller arena; `Schema` accessors → public fields; reference/record identity (`==`) → lookup by JSON pointer/site; encode plan closures → a `Plan` tree; OCaml `Map` order kept by sorted child lists; `Canonical.content_hash` → std Sha256; cyclic-list hardening inputs → finite repetitions | no GC/closures | `wiretype *` (all vectors; benchmark.ml not ported) |
| `eio_actor/*` → `actor/*` | `handle` is synchronous (ADR §5.2); an OCaml handler that suspended becomes an effect: `init`/`onEffect` may return `.pending` and resume via `ctx.complete`, registering on `ctx.cancel`; `on_stop` is synchronous; `Eio.Switch` → `Scope` (enter/exit/fail, no `run`); fibers' promises/conditions/timers → caller-owned waiters and `Call`/`Watcher` structs; `spawn`/`Supervisor.create`/`System.create` heap-allocate and need explicit `destroy`; restart `History` bounded at 64 entries; `Actor_system.run` dropped, `shutdown` parks a Promise waiter and caller cancellation of a pending shutdown is not modelled; `Invalid_argument` → `error.InvalidArgument`; exceptions → Zig errors (`error.Canceled` = cancelled) | no fibers/effects, no GC | `actor *` (all eio_actor tests; supervised timer restart moved to supervisor_test; `test_run_reraises` → parent-scope failure) |
| `observability/logs` | no global `Logs`: an explicit `Reporter` (per-source levels, trusted components, clock, output sink) and an `Adapter` observer; untyped messages are `Reporter.message(component, level, text)` with no header or tags; records over 4096 bytes are dropped | no global logging library in Zig | `observability json` |
| `observability` test `fibers` | two interleaved RunQueue tasks instead of `Fiber.pair`; the root spans are recorded up front because a Zig span callback cannot suspend | no fibers | `observability fibers` |
| `ppx_wiretype` / `ppx_wiretype_runtime` → `wiretype/derive.zig` | attributes are `wiretype`/`wiretype_fields` declarations checked at comptime (ppx diagnostics are compile errors; `diagnostics.py` not ported); typed `encode`/`decode` go through `toValue` + `Interp`, not the generated `Codec.Read`/`Codec.Write` fast path; schemas are built into a caller arena (`Codec.init`), not at module initialization; the descriptor type name comes from `Options.name` (default: the Zig type name); benchmark not ported | no ppx in Zig; the interpreter is the spec the fast path is tested against | `wiretype derive *` (vector descriptors, round trips, all 26 differentials) |
| `tools/thrift_gen` | emits Zig (`zig --out DIR`): one self-contained file per IDL with `Define(wire, imports)`; enums are non-exhaustive `enum(i32)`; optional record-typed fields are boxed `?*const T`; strings are copied into the decode arena; handlers are duck-typed `Dispatcher(H)`; clients take a comptime `Transport`; fixtures are generated at build time and attached as anonymous imports; handler methods may return any error (a handler failure for the transport) | D7 | `thrift_gen *` (round trips, hardening, in-process RPC exchange, `compat`) |
| `lns_domain` identifiers | `include Slug`/`include Positive_int64` → the type functions `Slug(name)`/`PositiveInt64(name)`, one distinct type per OCaml module; slugs are an inline `[63]u8` (values, never borrowing); `Eui64`/`DevAddr` store `u64`/`u32` with `ofInt64`/`toInt32` as the signed views; `to_string` returns a fixed array or writes into a caller buffer | identifiers are values (§6) | `identifiers *` |
| `lns_domain` `Dedup` | an aggregate is a value with a fixed `[15]Reception` (`add` returns the updated copy); `?window_ns` → `?i64`; `Invalid_argument` → `error.InvalidArgument`; `finalize` sorts all receptions at once (gateways are distinct, so the order equals sort + merge) | no allocation per uplink | `dedup resolution *` |
| `lns_domain` `Tx_reservation` | **mutable** set with storage preallocated to `capacity` (`empty(gpa, …)`, `deinit`, `clone` where OCaml keeps an older value); `reserve` returns `?Error`; `of_list` → `Result`; `earliest_fit` jumps past overlapping reservations instead of scanning a sorted copy (same first fit, checked exhaustively) | no allocation per reservation | `tx reservation acceptance *` |
| `lns_domain` `Class_b` | `Gps_time.t` → `GpsTime`; `beacon_time` → `u32` (the MAC codec field); slot lists → `Slots` (≤128); the `offset` closure → a context plus a comptime function | no closures | `class b acceptance` |
| `lns_domain` `Resolution`, `Dev_addr_alloc`, `Payload_*`, `Rx1_plan`, `Attempt`, `Fcnt_up` | `(candidate * mic) list` → `[]const Checked`; `is_in_use` → a context with `isInUse`; `Payload_decode` takes an arena; `Payload_schema_ref.schema_id` borrows; `Attempt.Unknown`/`Fcnt_up` fingerprints borrow; optional labelled arguments → nullable parameters | no closures, no GC | `join allocation *`, `payload acceptance *`, `downlink *`, `fcnt up *` |
| `test/lns_domain` | fixed seeds use `std.Random.DefaultPrng` with the OCaml seed values (the checks are properties, not sequences); `Tx_reservation` tests clone where the OCaml test reuses a value | — | as above |
| `basic_station_server` service | Eio fibers → one state machine per connection on libuv: the handshake `Timeout` is a `Clock.Timer`; the writer fiber is a `RunQueue` task writing one item per drained transport (enqueues made while input is processed are written after it, as Eio schedules them); `submit_uplink` completes a `Submission` (reading pauses; cancelled when the connection ends); `on_confirm` → `Confirm`; `run`'s fiber → the listener accept callback, `cancel` ends it; `await_ingress`/`await_outbound` → `work_changed` with `ingressWork`/`outboundWork`; `sender` names its connection by serial; `Tls.Config.server` → `Net.TlsServer` (renegotiation and early data cannot be enabled, so `validate` has no TLS case); a close waits, bounded by the handshake timeout, for written bytes to reach the kernel (not on cancellation) | single loop thread, no GC (§3, D6) | `service *` |
| `basic_station_server` framing and upgrade | `Ws.make_read_frame`/`write_frame_to_buf` → `station_server/websocket.zig`, incremental over received bytes (same checks, order, reasons and close codes); Cohttp's request parser → `station_server/upgrade_request.zig` (the `http` parser's token, header-key and trimming quirks; `is_valid_uri`); `Certificate_credentials` takes certificate DER | no Cohttp/ocaml-websocket in Zig; no custom TLS (shim) | `websocket *`, `upgrade request *`, `transport *` |
| `lw_uv` shim (D6) | `lw_tls_server_new` (TLS 1.2–1.3, no renegotiation/tickets/early data, optional client CA with `SSL_VERIFY_FAIL_IF_NO_PEER_CERT`, test-only `verify_time`), `lw_tcp_listen`; every connection reports its end (EOF/`UV_EPROTO` through the read callback), drain, shutdown with close_notify, peer certificate DER; wrapped by `src/lib/uv.zig`. `src/cshim/lw_tls_fixture.c` (test builds only) generates P-256 certificates and drives a non-blocking OpenSSL client | `station_tls_fixture.ml` used ocaml-tls and X509 | `transport mutual TLS`, `transport wss` |
| `test/basic_station_server` | `immediate_downlink` builds the Class C timing with `Bs.dnmsg` instead of `Lns_cli.Downlink_dispatch.to_station` (ported with `lns_cli`, tier 8); `blocked_writer` adopts a mock `Transport` instead of `Eio_mock`; `drain`/`isolated_ingress` complete or cancel `Submission`s instead of resolving promises; mutual TLS also checks the accepted case | — | as above |
| `argv` package (Cmdliner) | only the features the tagline command lines use (no positional arguments, completion or `CMDLINER_LEGACY_PREFIXES`); environment variables as in Cmdliner (`Opt.env`, `Command.envs`, an ENVIRONMENT section), read only through `parseEnv`; the root help also lists `serve`, which `cli.exe` lacks; help is always the plain page (`--help=auto|pager|groff` print it too); the program name is the executable's (`tagline`), not `cli`; the `lns` group is listed but has no commands until `lns_cli` (tier 8): `tagline lns` exits 1 | one parser, no pager or groff | `argv/src/test/parser_test.zig` (the parser); `lns_cli/test/argv_test.zig`: every usage error and help page captured from `cli.exe` (NO_COLOR=1 TERM=dumb), byte for byte |
| `src/main.zig` dispatch | `src/app/cli.zig` parses every command line: `lns`, `lorawan` and `serve` (the platform server, configured by options with `TAGLINE_*` fallbacks; secrets are environment-only); bare `tagline` runs `serve`, an unknown command is a usage error (124) | one binary (D2) | the tests in `src/app/cli.zig` |
| `lorawan_cli` `command` | Eio fibers → a libuv state machine: SIGINT/SIGTERM are `uv_signal_t` handles; the standby lock poll (10 ms) and drain poll (1 ms) are runtime `Clock` timers; the consumer is a `Stream` taker task; the bound socket is created with `socket`/`bind` and served with `Listener.ofSocket` (so bind and inherited sockets share one path); logs are `logger` JSON records whose `message` is the OCaml text; help says `$(mname) lns serve` instead of the literal `cli lns serve` | no fibers; one binary | `udp_cli.py`, `green_blue_cli.py` (unchanged, against `zig-out/bin/tagline`) |
| `lns serve`, `lorawan serve`, `tagline-lns-join` startup output (2026-12-28) | the OCaml stdout/stderr lines (`udp listening on …`, `join service healthy …`, `lns: …`, `lorawan: …`, `lns-join: …`) are gone. Startup and shutdown are `lib/logger` JSON events on stderr: `listener_started`/`listener_failed` (scopes `lns.udp`, `lns.rpc`, `lns.metrics`, `lns.station`, `lorawan.serve`, `lns.join`, with the bind address and port, inherited fd name or socket path, and the error), `startup_failed`, `lns.store started`, `lns.join ready`, `lns stopping`. Command-line usage errors stay plain text | the same startup pattern as the platform server; logs are machine-readable | `src/app/lns/test/startup_test.zig` (`lns startup: *`), which replaces the startup checks of `serve_cli.py`, `udp_cli.py` and `green_blue_cli.py` (§9) |
| `lorawan_cli` `handover`, `systemd` | libc calls (`unix.zig`: errno as `Unix_error` text); `stat`/`fstat` through `statx` (Zig 0.17 has no Linux `struct stat`); messages in fixed 512-byte buffers; `open_lock` returns its failure instead of raising; `SO_TYPE` compared with `SOCK_DGRAM` directly | no exceptions | `systemd_test`, `green_blue_cli.py` |
| `test/lorawan/{listen,systemd}_test` | placed under `src/app/lns/lorawan_cli/test/` (not in the `lorawan` package): they test app code, and lib never imports app | layering rule | — |
| `lorawan/gwmp/udp_listener.zig` logs | warning texts (allowlist rejection, table full, queue full, reply failure) now carry the OCaml wording in `message`; the structured fields stay | operators and `udp_cli.py` match on the text | `udp_cli.py` |
| `thrift_wire` `Rpc` async / generated `AsyncDispatcher` | OCaml handlers suspend inside `dispatch` (fibers). Zig adds `wire.Rpc.AsyncDispatch(Call)`, `Responder(Call)`, `beginCall` and `AsyncRouter(Call)`, generic over the transport's in-flight `Call` (`transport.Dispatch` is `AsyncDispatch(transport.Call)`). `thrift_gen` also emits `AsyncDispatcher(H, Call)`: the envelope and arguments are decoded at once, as in `dispatch`, then `H.<m>(reply: *<m>_reply, args)` completes `reply.ok`/`declared`/`fail` now or later; `reply.call().cancel` is the Eio cancellation. Generated responders capture the call generation; a completion after cancellation or request-slot reuse is ignored. Replies are byte-identical to `Dispatcher(H)` | no fibers; lns_rpc long-polls and awaits the store | `thrift_gen async service matches the synchronous dispatcher`, `thrift_gen async router`, `thrift_eio async dispatcher` |
| `lns_store` layout | `lns_store.ml`'s nested `Join_tx`/`Uplink_tx`/`Downlink_tx` are `store/{join_tx,uplink_tx,downlink_tx}.zig`, sharing `store/common.zig` (error type, sessions, `protect_result`/`tx` plumbing, event and ACK writers); `store.zig` re-exports them. The test-only dune copies `migration_fixture.ml`/`payload_refs_fixture.ml` are not ported: the tests import `schema.zig` (open with `schema.migrations[0..n]`) and `payload_refs.zig` | one file per module is easier to review than a 2,000-line root | `lns_store *` |
| `lns_store` functions | every function takes a result `arena`; body functions return `Fault!Result(T, Error)` (`Fault = Db.Fail || Allocator.Error`) and `inTx` commits on return and rolls back on a Zig error, like `Storage.Db.tx` on an exception; optional labelled arguments (`?class_b`, `?mac_only`, `?rx1_mono_ms`, `?max_versions`) → leading nullable parameters; `commit_gps`/`commit_immediate` take a `Radio` struct; `cursor_key ~random` takes a value with `bytes(arena, n)`; `Invalid_argument` → `error.InvalidArgument`; receipt `Int64.of_string` → `parse.int64OfString` (golden-tested against OCaml) | no GC, closures or exceptions | `lns_store schema *`, `lns_store management *` |
| `lns_store` `Service` | `Domain_manager` + `Executor_pool` → one writer `std.Thread` and `reader_count` reader threads; Eio streams → intrusive FIFOs under one `std.Io.Mutex` with the same capacities and priority order (deadline, normal, maintenance); the awaited promise → `Job.complete` on the loop thread through a `uv_async_t` (`Op(Ctx, T, E)` is the typed wrapper); `with_service` → `start` (blocks until every connection is open) … `shutdown` (blocks while workers drain, then runs completions) + `destroy`; `stop` is the non-blocking half of shutdown; a job's Zig error reaches its completion instead of being re-raised in the caller | §5: storage threads, completions on the loop | `lns_store service *` |
| `test/lns_store/service_test` | promises and fibers → atomics and a private uv loop; `cancelled_wait_test` and `exception_test` → one test where `destroy` drains a still-running accepted job (Zig has no cancellation of a plain wait); "shutdown has not completed" is checked after `stop` | no fibers | `lns_store service *` |
| `test/lns_store/schema_test` | split by section into `schema_test.zig`, `schema_downlink_test.zig`, `schema_payload_test.zig`, `schema_join_test.zig`; `Sqlite3.row_data` comparisons → rendered `support.cells` text; the forked cursor-key startup race → two threads with their own connections (same SQLite locks) | no `fork` inside the test runner | as listed |
| storage query helpers | `inTx`, `collect`, `countRows`, the column readers and `Fault`/`storageFail` moved from `store/common.zig` to `lib/db/lns_storage/query.zig` (`lns_storage.Query`); `store/common.zig` re-exports them | `lns_store` and `lns_join` share the plumbing without `lns_join` importing `lns_store` | `lns_store *`, `lns_join *` |
| `lns_join` `Commissioning` | `now_monotonic_ms : unit -> int64` → `Clock{context, now_ms}` (`Clock.fixed` for tests); `?boot_id`/`?protect_join_state` → explicit parameters; every function takes a result `arena`; `Db.protect`(`Db.tx`) → `protectResult(query.inTx(...))`; `Eqaf.equal` → a constant-time compare; `list_pending` returns `Page{handoffs, next_cursor}` | no closures or optional arguments | `lns_join *` |
| `lns_join` `Service` | the first-class `Rpc.Handler` module → `Handler{observer, boot_id, clock, db}` over the generated synchronous `JoinService.Dispatcher`; `failwith "unexpected …"` → `error.UnexpectedJoinServiceTransitionError` (INTERNAL_ERROR reply); `join.thrift` is generated by `thrift_gen` in `build.zig` (`lns_join_idl`) and bound in `join/join.zig` | no first-class modules | `lns_join service *` |
| `test/lns_join/*` | `with_path`/`with_db`/`with_sql` → `join/test/support.zig` (`TempPath`, `openDb`, `openSql`); `snapshot` row lists → rendered `support.cells` text; OCaml structural `=` on errors/credentials → `errorEql`/`credentialEql` | no polymorphic equality | `lns_join commissioning *`, `lns_join transaction *` |
| `bin/lns_join` | executable `tagline-lns-join` (D2) rooted at `src/lns_join_main.zig`; Eio fibers → one libuv loop: `uv_signal_t` for SIGTERM, `uv_timer_t` for the 1 s expiry sweep and the 2 s drain bound, a uv stream for `--stop-on-stdin-eof`; Cmdliner → `parse` with Cmdliner's exit codes (123 runtime error, 124 usage); the observer's clock is `uv_hrtime` and its randomness `arc4random_buf` | no Eio or Cmdliner | `lns_join main *`, `lns_join service *`; the OCaml `service_test.exe` passes against `zig-out/bin/tagline-lns-join` |
| `lns_join_client` | blocking fiber calls → callbacks on the loop thread with a caller-owned result `arena`; the generated client encodes through a capturing transport and decodes the reply through a replaying one (no hand-written codecs); `Timeout.run` → a `core.Clock` budget timer covering connect + exchange, an over-budget reply is a timeout; the in-process client completes on a later loop turn; `Invalid_argument` → `error.InvalidArgument`; no in-flight cancellation (Eio cancellation) | §5: everything on the loop | `lns_join client *` |
| `test/lns_join/service_test`, `client_test` | dune `%{exe:...}` → build option `lns_test_paths.lns_join_exe`; `Eio.Process` → fork/execve + waitpid; the blocking client call → loop spinning until the callback ran; `Eio_mock.Net` → a missing socket (budget drained before libuv reports the connect) and a server that never answers, with the client on `core.MockClock` | no Eio mocks | as listed |

## 11 · Running it

```sh
# from ~/Code/manhattan
python3 zig-rewrite/scripts/map_ocaml_modules.py --src tagline-lns/tagline-lns \
  --map zig-rewrite/targets/tagline-lns/map.json --target tagline --out tagline/docs/lns-port/MODULES.tsv
# from tagline/: regenerate the check root for tier N, then type-check it
python3 ../zig-rewrite/scripts/gen_check_root.py --modules docs/lns-port/MODULES.tsv --target . \
  --gates docs/lns-port/GATES.tsv --max-tier N
zig build -Dsrc-dir=$PWD/src/ port-check
```

Workflows: copy `zig-rewrite/workflows/*.js` to `.claude/workflows/` and pass `args.repo=<this repo>`, `args.srcRepo=<source>`, `args.port='lns-port'`, `args.skillDir=<zig-rewrite>`, and rows of `MODULES.tsv` (`exists=y` rows run in merge mode).

Order: **prep review of this file → trial (3 tier-0 files: `lorawan_crypto/key.ml`, `lorawan_crypto/ping_slot.ml`, `wiretype/canonical.ml`) → phase 0 → 1 → 2 (tier by tier) → 3 → 4 → 5 → 6.**
