# Outbox load benchmark

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

This is the reproducible reference run for the ADR-003 outbox load slice. The
benchmark is opt-in and uses a temporary SQLite database, four independent
writer connections, the application's WAL and `synchronous=FULL` settings, a
relay with an in-memory acknowledged transport, and labelled aggregate IDs for
tenant observations. The labels are measurement metadata; the current schema
does not provide tenant isolation or a tenant-aware scheduling policy.

## Command

Run from the repository root:

```sh
make tagline-host-outbox-bench TAGLINE_OUTBOX_BENCH_ARGS='--duration-ms 1000 --warmup-ms 100 --enqueue-rate 200 --writers 4 --tenants 4 --batch-size 25 --payload-bytes 128 --queue-limit 1000 --output /private/tmp/outbox-load-run.txt'
```

The benchmark accepts the same options for shorter or larger experiments. It
does not run as part of the ordinary host test or CI targets.

## Environment and workload

- Date: 2026-11-11
- Compiler: Zig 0.16.0
- Build mode: `ReleaseSafe`
- Host: macOS, `aarch64`
- Warm-up: 100 ms
- Measurement duration: 1000 ms
- Enqueue rate: 200 events/second
- Writers: 4; tenants: 4; batch size: 25
- Payload: 128 bytes; queue limit: 1000
- Fixture: 200 generated events, all acknowledged
- Warm-up scope: relay/libuv/database initialization only; writer traffic begins
  at the measured interval and is paced across its full duration.

## Observed runs

Both runs completed successfully with no writer errors, no busy errors, no
queue-limit rejections, and no delivery loss or duplication. Percentiles are
publish-to-ack samples measured from benchmark-owned monotonic enqueue
timestamps and are ordered as required.

```text
run=a queue_depth_samples=43906 queue_depth_peak=1 delivered=200 delivery_rate_per_sec=200.00 latency_samples=200 latency_p50_ns=266000 latency_p95_ns=447000 latency_p99_ns=552000 commit_samples=200 commit_p50_ns=94000 commit_p95_ns=196000 commit_p99_ns=298000 peak_allocator_bytes=413193
measurement_elapsed_ms=1000 measurement_generated=200 measurement_delivered=200
run=b queue_depth_samples=44622 queue_depth_peak=1 delivered=200 delivery_rate_per_sec=200.00 latency_samples=200 latency_p50_ns=253000 latency_p95_ns=519000 latency_p99_ns=1473000 commit_samples=200 commit_p50_ns=89000 commit_p95_ns=162000 commit_p99_ns=245000 peak_allocator_bytes=413191
measurement_elapsed_ms=1000 measurement_generated=200 measurement_delivered=200
tenant=0..3 each generated=50 delivered=50 service_share=0.2500 (both runs)
writer_errors=0 writer_busy_errors=0 queue_limit_rejections=0 queue_bound=within_limit (both runs)
```

The bounded pressure reproduction below intentionally outpaces the relay. It
finishes with a partial report instead of discarding the evidence:

```sh
make tagline-host-outbox-bench TAGLINE_OUTBOX_BENCH_ARGS='--duration-ms 300 --warmup-ms 20 --enqueue-rate 2000 --writers 4 --tenants 4 --batch-size 1 --payload-bytes 16 --queue-limit 1 --output /private/tmp/outbox-pressure.txt'
```

```text
workload=duration_ms:300 warmup_ms:20 tenants:4 writers:4 batch_size:1 enqueue_rate:2000 payload_bytes:16 queue_limit:1 generated:600
queue_depth_peak=600 queue_limit_rejections=3720 queue_bound=pending_backlog_exceeded_admission_limit
reconciliation=bounded_partial generated=600 delivered=0 pending_or_processing=600
measurement_elapsed_ms=300 measurement_generated=600 measurement_delivered=0 delivery_rate_per_sec=0.00
latency_percentiles=unavailable commit_samples=600 commit_p50_ns=66000 commit_p95_ns=123000 commit_p99_ns=299000
```

This pressure command returns a diagnostic non-zero status because delivery is
incomplete, while still writing the bounded summary and demonstrating that
queue pressure and writer outcomes are observable. The queue limit bounds the
relay's admitted processing work; pending rows can exceed it when producers
outpace the relay.

Queue depth is sampled from pending plus processing rows. The queue-limit
setting bounds relay admission through `claimReadyBounded`; it is not an
enqueue quota, so a workload that produces faster than the relay may still
accumulate pending rows. Delivery and publish latency are measured from a
benchmark-owned monotonic enqueue timestamp to the acknowledged publish.
`peak_allocator_bytes` is the high-water mark of the benchmark-owned debug
allocator's outstanding allocations, not process RSS.
Writer contention results are specific to this host, SQLite build, filesystem,
and configured five-second busy timeout; they are not production limits.
