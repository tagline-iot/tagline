# Implementation slice: outbox-load-tests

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

Add sustained outbox load benchmarks covering queue depth, SQLite writer contention, delivery throughput, latency percentiles, memory use, and multi-tenant fairness with documented results.

## Requirement IDs

ADR-003 Load tests,slice 9

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-003 Load tests, slice 9 | [ADR-003 Storage model and Consequences](../../../adr/0003-transactional-outbox.md#storage-model) requires bounded relay batches, queue/backpressure and delivery metrics; the [implementation queue](../../SLICES.md) assigns queue depth, writer contention, delivery rate, latency, and multi-tenant fairness benchmarks to this slice. | The benchmark harness should own workload generation and measurement in a new application outbox benchmark module (registered by `build.zig` as an explicit benchmark step); `src/app/repository/impl/outbox_repository.zig` owns queue-depth/claim/ack SQL; `src/app/outbox/relay.zig` owns relay throughput and counters; `src/app/outbox/transport.zig` supplies the synchronous publish boundary; `src/app.zig`/`src/app/migrations.zig` define the WAL/FULL database and outbox fixture; `Makefile` may provide the reproducible wrapper. The measured report belongs in a new `docs/reference/` outbox benchmark page. | Add a sustained, configurable benchmark workload with warm-up and measured intervals. Capture queue depth over time and peak, concurrent-writer commit latency/contention and errors, delivered count/rate, publish-to-ack latency samples with p50/p95/p99, peak allocator memory, and per-tenant-labelled event counts/service share. Assert non-zero work, ordered percentiles, no loss/duplication in the deterministic fixture, bounded queue/backpressure behavior, and cleanup; report actual run metadata/results rather than performance thresholds. | An opt-in benchmark command runs repeatedly to completion and emits machine-readable or stable text output containing every required metric, with `p50 <= p95 <= p99`, delivered totals matching the generated fixture, bounded queue depth, and per-tenant fairness observations. The committed reference report includes the exact command, date/compiler/build mode, host/workload parameters, raw summary, and machine-specific caveat. |

## Scope

### Included

- Add one explicit benchmark runner/harness, not a default unit test, with
  configurable duration, tenant count, writer count, batch size, enqueue rate,
  payload size, queue limit, and output path/format. Use temporary SQLite
  files and the existing `App`, repository, relay, transport, and allocator
  boundaries; keep network I/O and benchmark-only policy out of `src/lib`.
- Run a warm-up followed by a sustained measurement interval. Generate
  pending events for several labelled tenants, exercise multiple SQLite writer
  threads/connections, and let the relay publish through an in-memory
  acknowledged transport. Sample queue depth, writer wait/commit outcomes,
  delivery counters, per-event monotonic latency, and allocator memory at a
  documented cadence. Compute at least p50, p95, and p99 from sorted samples.
- Include a controlled queue-pressure/backpressure scenario and a balanced
  multi-tenant scenario. Report each tenant's generated and delivered counts,
  service share, and skew/fairness interpretation; do not invent an SLO absent
  from ADR-003.
- Add focused benchmark assertions/tests for percentile ordering, empty or
  undersampled input, counter reconciliation, queue-depth sampling, writer
  failure/lock-busy accounting, and cleanup of relay threads, database
  handles, allocator state, and WAL/SHM temporary files.
- Add a human-readable reference report under `docs/reference/` containing the
  measured result from the testing role and the reproducibility instructions.
- Add only the build/Makefile wiring needed to invoke the benchmark
  explicitly; ordinary `make tagline-host-test` and host CI remain focused on
  correctness tests and do not run a multi-second load test implicitly.

### Excluded

- Production relay, repository, schema, migration, transport, tenant-routing,
  and public API behavior changes unless the smallest additive seam is needed
  to observe an already-existing metric. In particular, do not add a
  `tenant_id` column or claim tenant isolation from this benchmark.
- Real MQTT/HTTP brokers, network latency, process-kill/OS fault simulation,
  cross-host orchestration, replication, or benchmark-driven tuning and
  pass/fail performance thresholds.
- Exactly-once claims, a new scheduler/fairness policy, or changes to retry,
  retention, backpressure, and lease semantics. The benchmark observes the
  current behavior and should fail if it loses or duplicates its deterministic
  fixture unexpectedly.
- UI tests and unrelated kvstore benchmarks; no `ui/` or `kvstore/` paths are
  in scope.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | not applicable: no `ui/` paths are in scope |
| Focused benchmark behavior | always | `make tagline-host-outbox-bench` (or the exact explicit benchmark target added by coding), repeated with a second temporary output/cache directory; inspect non-zero throughput, queue bound, delivered-count reconciliation, ordered p50/p95/p99, memory fields, and tenant fairness fields | passed: two independent normal runs reconciled 200/200 deliveries with ordered delivery/commit percentiles, bounded queue depth, memory, writer counters, and equal tenant shares; the pressure run retained a bounded partial report and returned exit 2 with `DeliveryCountMismatch` |
| Correctness regression | always | `make tagline-host-test TAGLINE_TEST_FILTER='outbox'` and `make tagline-host-ci` | passed: both commands exited 0 |
| Formatting and scope | always | `zig fmt --check build.zig src` and `git diff --check` | passed: both commands exited 0 with no output |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | passed: `errors: 0`, `issues: []`, `warnings: 0`, `ok: true` |

## State

- Status: `ready_for_owner_review`
- Owner review: `architecture_pass` (pass 7 correction review)
- Last workflow result: `pass`

## Handoffs

- [Planning](PLANNING_HANDOFF.md)
- [Coding](CODING_HANDOFF.md)
- [Testing](TESTING_HANDOFF.md)
- [Architecture](ARCHITECTURE_HANDOFF.md)

## Failure, restart, and resource cases

- A writer encounters `SQLITE_BUSY`/busy-timeout, a transaction fails, or a
  writer thread exits: record the error and wait/commit outcome, release its
  connection/statements, and let the harness finish with a clear failure or
  bounded partial-result report; never count failed writes as delivered.
- The relay is stopped during a non-empty queue or after a publish attempt:
  join the worker, close libuv handles, inspect pending/processing/delivered
  states, and distinguish expected undelivered work from lost or duplicated
  fixture events. A second run must start from a fresh temporary database.
- Queue pressure reaches the configured limit: depth must not exceed the
  limit admitted by `claimReadyBounded`; record rejections and ensure the
  benchmark does not hang while waiting for drain.
- Empty/short workloads, zero latency samples, insufficient samples for a
  requested percentile, allocation failure, output failure, and clock or
  counter overflow must produce an explicit error/limited result rather than
  fabricated percentiles.
- Repeated runs and all early-return paths must release claimed event buffers,
  relay threads, timers/async handles, SQLite statements/connections, and
  temporary database plus WAL/SHM artifacts.
- The fairness workload must distinguish generated, attempted, delivered,
  and failed events per tenant label, and state that existing schema metadata
  is a measurement label rather than a persisted tenant isolation guarantee.

## Remaining limitations

- ADR-003 names the outcomes and metrics but provides no benchmark duration,
  hardware, percentile sample count, fairness formula, or performance SLO.
  Coding must choose reproducible defaults and record them with the result;
  acceptance is metric presence, reconciliation, ordering, and boundedness,
  not a host-dependent numeric threshold.
- The application outbox schema currently has no `tenant_id` column. The
  benchmark can label tenants through existing event metadata (for example,
  aggregate IDs) and compare service shares, but it cannot prove tenant-aware
  scheduling, isolation, or quota enforcement. A future schema/policy slice
  would be required for that claim.
- Peak memory measurement depends on a benchmark-owned allocator/statistics
  seam and may observe only allocations made through that allocator; it must
  document the measurement boundary rather than imply whole-process RSS.
- SQLite writer contention is measured on this host and configured
  `busy_timeout`; it is not a portable upper bound on production contention.
- No separate ADR or guide is needed: ADR-003 remains the decision source and
  the new reference page is the persistent command/result record. The UI gate
  does not apply.

## Slice sizing

This is one reviewable slice: one opt-in harness, one benchmark result page,
and small build/test wiring exercise the same outbox workload and measurement
boundary. The six requested observations are correlated outputs of the same
run, while schema changes, fairness policy, and production tuning are
explicitly excluded. The expected implementation is a few hundred lines plus
the documented result; no split is proposed.
