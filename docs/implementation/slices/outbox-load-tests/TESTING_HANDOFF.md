RESULT: pass

## Session

Independent testing role, correction pass 7 of 10, Codex (model not exposed), 2026-11-11.

## Changed paths

- `docs/implementation/slices/outbox-load-tests/TESTING_HANDOFF.md`: replaced this handoff with correction-pass evidence.
- No tests, fixtures, or production code were changed.

## Requirement mapping

- `ADR-003 Load tests, slice 9`: **pass**. The opt-in benchmark emitted queue depth/peak and rejections, writer error and busy counters, delivery totals and rate, p50/p95/p99 delivery and commit latency, allocator peak bytes, and per-tenant generated/delivered/service-share lines.
- Sustained normal workload: **pass**. The 1000 ms, 200 events/sec, four-writer/four-tenant run generated and delivered 200/200 events, had queue peak 1/1000, zero writer/busy errors, ordered percentiles, and equal tenant shares.
- Multi-tenant workload: **pass**. The three-tenant run generated and delivered 92/92 events with tenant counts 31/31, 31/31, and 30/30 and service shares 0.3370/0.3370/0.3261.
- Queue pressure and partial reporting: **pass**. The queue-limit-1 run emitted a bounded partial report with 600 generated, 0 delivered, 3646 rejections, unavailable delivery percentiles, available commit percentiles, and the expected `DeliveryCountMismatch` exit.
- Overflow and writer failure: **pass**. Focused tests passed, the oversized CLI workload returned explicit `Overflow`, and the real writer-path fault fixture recorded the injected step failure, kept generated work at zero, and verified the rolled-back database reopened with zero outbox rows.
- Cleanup: **pass for observed runs**. Normal, pressure, and overflow runs left no `/tmp/tagline-outbox-benchmark-*`, WAL, or SHM artifacts; the writer failure fixture used temporary-directory cleanup and successfully reopened the database after rollback.

## Commands and results

- `make tagline-host-test TAGLINE_TEST_FILTER='benchmark|outbox'`: passed, exit 0.
- `make tagline-host-outbox-bench TAGLINE_OUTBOX_BENCH_ARGS='--duration-ms 300 --warmup-ms 20 --enqueue-rate 300 --writers 4 --tenants 3 --batch-size 10 --payload-bytes 16 --queue-limit 100 --output /private/tmp/outbox-testing-normal.txt'`: passed, exit 0; 92/92 delivered, queue peak 1/100, zero writer/busy errors, ordered delivery 327000/575000/1791000 ns and commit 135000/260000/335000 ns percentiles, allocator peak 123849 bytes, and tenant shares 0.3370/0.3370/0.3261.
- `make tagline-host-outbox-bench TAGLINE_OUTBOX_BENCH_ARGS='--duration-ms 1000 --warmup-ms 100 --enqueue-rate 200 --writers 4 --tenants 4 --batch-size 25 --payload-bytes 128 --queue-limit 1000 --output /private/tmp/outbox-testing-sustained.txt'`: passed, exit 0; 200/200 delivered, queue peak 1/1000, zero writer/busy errors, delivery percentiles 275000/1667000/2219000 ns, commit percentiles 102000/279000/611000 ns, allocator peak 413169 bytes, and four equal tenant shares.
- `make tagline-host-outbox-bench TAGLINE_OUTBOX_BENCH_ARGS='--duration-ms 300 --warmup-ms 20 --enqueue-rate 2000 --writers 4 --tenants 4 --batch-size 1 --payload-bytes 16 --queue-limit 1 --output /private/tmp/outbox-testing-pressure.txt'`: returned exit 2 as expected; emitted the partial report described above and `error: DeliveryCountMismatch`.
- `make tagline-host-outbox-bench TAGLINE_OUTBOX_BENCH_ARGS='--duration-ms 18446744073709551615 --enqueue-rate 2'`: returned exit 2 with explicit `error: Overflow` before allocation.
- `make tagline-host-ci`: passed, exit 0.
- `env ZIG_LOCAL_CACHE_DIR="$PWD/.zig-local-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache" zig fmt --check build.zig src && git diff --check 71c76c1cfe13ba339f15601cad836eef2b7f9f4a`: passed, exit 0 with no output.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`: passed, exit 0; `errors: 0`, `issues: []`, `warnings: 0`, `ok: true`.
- `find /tmp -maxdepth 1 -type f \( -name 'tagline-outbox-benchmark-*' -o -name 'tagline-outbox-benchmark-*.db-*' \) -print`: passed, no output.

## Findings

- No blocking testing findings. The correction's checked deadline/index paths and injected real SQLite writer failure are exercised by the focused suite and the runtime overflow/fault checks.
- Queue pressure intentionally reports `queue_bound=pending_backlog_exceeded_admission_limit`: the relay admission limit bounds claimed relay work, while concurrent writers can leave a larger SQLite pending backlog. This matches the report's documented measurement boundary and is not treated as a normal-run failure.

## Limitations

- Cleanup of early-return executable paths was checked mechanically by artifact inspection after the observed runs and by the writer rollback/reopen test; there is no separate automated subprocess test for every early-return path.
- Percentiles, contention, and allocator values are host-specific; `peak_allocator_bytes` is allocator requested-byte high-water, not process RSS. Tenant labels are aggregate workload metadata, not proof of tenant isolation or tenant-aware scheduling.
- No UI gate applies.

## Next handoff

Architecture should re-inspect the corrected runtime arithmetic and writer fault seam, rerun the docs gate, and confirm the documented cleanup limitation is acceptable before finalizing the slice.
