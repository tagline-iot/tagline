# Implementation slice: kvstore-recovery-benchmark

<!-- docs-nav:start -->
[Docs](../../../README.md) · [All contents](../../../CONTENTS.md)

<details>
<summary>On this page</summary>

- [Objective](#objective)
- [Requirement IDs](#requirement-ids)
- [Scope and source of truth](#scope-and-source-of-truth)
- [Scope](#scope)
- [Acceptance gates](#acceptance-gates)
- [State](#state)
- [Handoffs](#handoffs)
- [Failure, restart, and resource cases](#failure-restart-and-resource-cases)
- [Remaining limitations](#remaining-limitations)
- [Slice sizing](#slice-sizing)

</details>
<!-- docs-nav:end -->

## Objective

Add crash/restart and WAL recovery tests, fault-injection coverage, and documented throughput and p50/p95/p99 latency benchmarks for the kvstore.

## Requirement IDs

ADR-002 §16,§17,S10

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-002 §16 | [ADR-002](../../../adr/0002-sqlite-kvstore.md) Decision: SQLite uses WAL and `synchronous=FULL` for critical state; Open validation requires supported backup/checkpoint and crash-recovery behavior to be documented. ADR-002 has no literal §16 heading, so this persistence/recovery text and the S10 queue entry are the operative source. | The standalone `kvstore/src/root.zig` lifecycle/schema boundary, its SQLite build wiring in `kvstore/build.zig`, recovery tests under `kvstore/src/`, and the recovery section of `kvstore/README.md` or a linked reference page. Do not use the root application database. | A subprocess test must write committed records, terminate at controlled crash points without `close`, reopen the same database, and assert committed records/versions/counters survive while incomplete transactions do not become visible. Exercise WAL presence, restart, checkpoint/reopen, and cleanup of `-wal`/`-shm` test artifacts. | `cd kvstore && zig build recovery-test --global-cache-dir /tmp/tagline-kvstore-recovery --summary all` passes repeatedly, with child exit/crash and parent reopen assertions; the package reference documents the tested checkpoint and crash-recovery support and its limits. |
| ADR-002 §17 | [ADR-002](../../../adr/0002-sqlite-kvstore.md) Consequences/Open validation: the design has a single-writer throughput limit and must be benchmarked before considering read pools or another backend. The supplied §17 label is not a literal ADR heading; this performance text and S10 are the operative source. | A package-local benchmark runner and build step in `kvstore/` using the public synchronous API, plus `kvstore/README.md` or a benchmark reference report containing the command, compiler/build mode, dataset/workload, hardware/date, sample count, and measured throughput and p50/p95/p99 latency. | Benchmark representative put/get and transactional write workloads at a fixed, documented dataset size; collect per-operation latency with a monotonic clock, sort samples, and report throughput plus p50/p95/p99. Keep benchmark output separate from correctness tests and make the workload reproducible/configurable. | `cd kvstore && zig build bench --global-cache-dir /tmp/tagline-kvstore-bench --summary all` emits a documented result with non-zero throughput and ordered `p50 <= p95 <= p99`; the report identifies the exact environment and warns that values are machine-specific. |
| S10 | [Implementation queue](../../SLICES.md) defines this slice as crash/restart and WAL recovery tests plus documented throughput and latency benchmarks after S08. The completed synchronous core, async worker, and QuickJS adapter are the callers/boundaries to preserve. | Extend only the standalone `kvstore/` test/build/docs boundary. Reuse public `Store`/`AsyncStore` APIs and existing worker-hook/poster seams; if a new fault seam is required, keep it test-only or injectable and preserve production ownership boundaries. | Recovery tests cover synchronous and worker-owned writes where applicable; fault tests cover injected open/migration/transaction/commit/post/worker-startup failures and allocation/cleanup paths, with subsequent reopen or shutdown checks. Existing CRUD, atomic, TTL, async, QuickJS, and isolation tests remain green. | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-kvstore-recovery-full --summary all` plus the focused recovery and benchmark commands, formatting/diff checks, and `dokku check --format json` all pass. |

## Scope

### Included

- A deterministic crash/restart harness that runs a child process against a
  temporary database, records which writes were committed before termination,
  reopens the file in the parent, and verifies WAL recovery and transaction
  atomicity without relying on a normal `Store.close` path.
- Focused WAL/checkpoint/reopen assertions and fault-injection coverage for
  the existing lifecycle, migration, synchronous transaction, async worker,
  host-post, startup, and allocation/resource failure seams. Faults must be
  deterministic and must prove no leaked statement, request, completion,
  worker, or temporary database sidecar remains.
- A package-local benchmark command that reports throughput and p50/p95/p99
  operation latency for documented single-writer workloads, with reproducible
  parameters and machine/compiler/build metadata.
- A human-readable recovery/benchmark reference in the package documentation,
  including the measured run captured by coding/testing, supported checkpoint
  behavior, crash-recovery guarantees, and the fact that benchmark numbers are
  environment-specific.

### Excluded

- Changes to the storage data model, public CRUD/scan/TTL/CAS/counter
  semantics, async ownership contract, QuickJS capability policy, or protocol
  handlers unless the smallest additive test seam is essential to exercising
  an already specified behavior.
- Replication, backup-service implementation, multi-process coordination,
  read pools, durability claims beyond SQLite's configured WAL/FULL behavior,
  production chaos tooling, and benchmark optimization or threshold claims.
- Changes under `src/`, `ui/`, or application/root SQLite infrastructure; the
  standalone package is the authoritative S10 target.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | `zig version`; `cd kvstore && zig build recovery-test --global-cache-dir /tmp/tagline-kvstore-recovery-a --summary all`; repeat recovery with `...-b`; `cd kvstore && zig build bench --global-cache-dir /tmp/tagline-kvstore-bench --summary all`; `cd kvstore && zig build test --global-cache-dir /tmp/tagline-kvstore-recovery-full --summary all`; `zig fmt --check src/*.zig build.zig`; `git diff --check`; inspect that SQLite handles remain private and that crash tests use isolated temporary paths. | pass: independent testing observed both recovery runs, configurable/default benchmarks, 49/49 full-suite tests, formatting, diff checks, and cleanup |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | pass: `errors: 0`, `warnings: 0`, `ok: true` |

## State

- Status: `ready_for_owner_review`
- Owner review: `pass`
- Last workflow result: `pass`

## Handoffs

- [Planning](PLANNING_HANDOFF.md)
- [Coding](CODING_HANDOFF.md)
- [Testing](TESTING_HANDOFF.md)
- [Architecture](ARCHITECTURE_HANDOFF.md)

## Failure, restart, and resource cases

- Child process exits at defined points before close/commit completion and is
  restarted against the same path; committed data must remain exact, partial
  transactions must be absent, and versions/counters must not advance twice.
- WAL mode is unavailable, checkpoint/reopen is interrupted, or sidecar files
  are present at open; the test must record the stable error/guarantee rather
  than silently deleting evidence. Do not claim recovery from arbitrary
  filesystem corruption.
- Inject failures at migration application/commit, synchronous transaction
  execution, async worker startup/dequeue, host completion post, and owned
  allocation/copy paths. Verify rollback or terminal shutdown is explicit,
  later operations/reopen behave as documented, and every statement,
  completion, request payload, worker, and budget reservation is released.
- Exercise repeated `close`/`deinit`, failed startup, queued and in-flight
  async work, dropped completions, and benchmark cleanup; no test may leave a
  live worker or test database sidecar.
- Benchmark empty/binary payloads and a representative fixed payload under a
  single writer, warm-up plus measured iterations, and enough samples for
  percentile calculation. Reject malformed/no-sample output and assert
  percentile ordering, but do not use a host-dependent performance threshold.

## Remaining limitations

- ADR-002's §16 and §17 references are not literal headings. This plan maps
  them to the ADR's explicit WAL/FULL, crash-recovery documentation, and
  single-writer benchmark obligations, matching the S10 queue entry.
- SQLite does not provide a portable, exact process-crash simulator through
  the current public API. Coding must choose a deterministic child-process
  termination and, if needed, a narrow test-only/injected failure seam; it
  must document what is simulated versus what is observed from SQLite.
- No benchmark baseline, hardware, or target latency threshold is specified.
  The first measured report is evidence, not a universal SLO; later changes
  should rerun the command under comparable metadata.
- Existing `WorkerHook` observes dequeue ownership but is not itself a fault
  injector. Preserve its host-neutral contract and avoid making the core
  depend on libuv, QuickJS, or application code.
- The UI gate does not apply because this slice changes no `ui/` paths. The
  package full suite and docs gate remain mandatory.

## Slice sizing

This remains one reviewable slice. Crash/restart tests, fault seams, and the
benchmark/report all exercise the same standalone SQLite/WAL boundary and
share the subprocess/temp-file/build infrastructure. Protocol recovery,
replication, and production chaos tooling are independent and excluded rather
than split into this slice.
