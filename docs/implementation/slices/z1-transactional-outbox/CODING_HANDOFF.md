RESULT: pass

## Session

Coding role, correction pass 5 of 10, Codex (model not exposed), 2026-11-16.

## Changed paths

- `src/app/outbox/benchmark.zig`: composed one tenant-scoped relay per requested tenant, retained stable tenant ID storage for relay lifetimes, woke and drained all relays, aggregated queue depth/acknowledgement metrics across tenants, and cleaned up every initialized relay.
- `docs/reference/outbox-load-benchmark.md`: updated the reference from label-only tenant metadata to the implemented tenant-scoped relay behavior and refreshed observed output.
- `docs/implementation/slices/z1-transactional-outbox/CODING_HANDOFF.md`: this handoff.

Existing sibling-slice and earlier outbox changes were preserved. No other role handoff or slicer report was edited.

## Requirement mapping

- **ADR-0004 §Z1 / ADR-0003**: The benchmark now exercises tenant-scoped durable outbox composition without weakening the repository boundary. The documented four-tenant run generated and delivered 200/200 events with zero pending rows. Focused tests and full host CI passed.
- **LUA-OUTBOX**: Every requested tenant receives a relay configured with its own tenant ID; claims, transport, acknowledgement, and reconciliation remain tenant-scoped. Two-tenant smoke output was complete at 10/10, with each tenant delivering 5/5.
- **FIX-DURABLE**: Relay initialization and shutdown use explicit cleanup for partially initialized and fully initialized relay arrays. Existing durable state-machine tests and full host CI passed; no schema or transition behavior was changed in this correction.
- **FIX-TENANTS**: Tenant IDs are stored in stable per-relay buffers rather than loop-local memory, preventing relays from aliasing the final tenant. Queue sampling and final reconciliation sum tenant-scoped rows, and the documented four-tenant run reported 50/50 delivery for each tenant.

Previous architecture findings were resolved as follows:

1. The benchmark now creates, starts, wakes, drains, stops, and deinitializes one relay per configured tenant. Arbitrary positive `--tenants` values are supported by the existing option and no tenant is left unserviced.
2. `docs/reference/outbox-load-benchmark.md` now documents required tenant isolation, one relay per tenant, a current successful four-tenant command/result, and the current pressure result.
3. A first two-tenant run exposed tenant-buffer aliasing in the initial implementation; stable allocated `[32]u8` storage per tenant fixed it, and the rerun passed.

## Commands and results

- `zig fmt src/app/outbox/benchmark.zig` — passed.
- `git diff --check` — passed.
- `make tagline-host-test TAGLINE_TEST_FILTER='relay tenant|relay composition|outbox|transaction.*outbox|restart.*outbox|tenant.*outbox'` — passed (exit 0).
- `make tagline-host-outbox-bench TAGLINE_OUTBOX_BENCH_ARGS='--duration-ms 100 --warmup-ms 20 --enqueue-rate 100 --writers 1 --tenants 2 --batch-size 1 --payload-bytes 1 --queue-limit 10'` — passed; generated 10, delivered 10, pending/processing 0, tenant 0 and tenant 1 each delivered 5/5.
- `make tagline-host-outbox-bench TAGLINE_OUTBOX_BENCH_ARGS='--duration-ms 1000 --warmup-ms 100 --enqueue-rate 200 --writers 4 --tenants 4 --batch-size 25 --payload-bytes 128 --queue-limit 1000 --output /private/tmp/outbox-load-run.txt'` — passed; generated 200, delivered 200, pending/processing 0, each tenant delivered 50/50.
- `make tagline-host-outbox-bench TAGLINE_OUTBOX_BENCH_ARGS='--duration-ms 300 --warmup-ms 20 --enqueue-rate 2000 --writers 4 --tenants 4 --batch-size 1 --payload-bytes 16 --queue-limit 1 --output /private/tmp/outbox-pressure.txt'` — expected diagnostic failure (exit 2 from `DeliveryCountMismatch`); output showed generated 600, delivered 0, pending/processing 600, queue peak 589, and 11012 queue-limit rejections. This is the documented bounded-pressure behavior.
- `make tagline-host-ci` — passed; formatting, host build, and complete host tests exited successfully.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` — passed: `{"errors":0,"issues":[],"ok":true,"warnings":0}`.
- `git diff --check` — passed.

## Findings

The prior architecture blockers are resolved. The benchmark supports the existing multi-tenant option with one tenant-scoped relay per tenant, and the reference documentation matches the implementation and observed runs.

## Limitations

- The pressure benchmark intentionally returns a non-zero diagnostic status because it outpaces relay admission; this is expected and documented.
- No network I/O, physical power-loss test, cross-database atomicity, exactly-once delivery, or multi-node coordination was introduced; these remain outside this slice.
- The worktree contains sibling `z1-runtime-storage-contracts` changes; they were preserved and not independently accepted here.

## Next handoff

The testing role should independently verify the stable tenant-buffer lifetime and all-relay lifecycle in the complete diff, then rerun the focused suite, full host CI, documented four-tenant benchmark, and docs gate. Architecture review should confirm queue-depth/acknowledgement aggregation, partial-initialization cleanup, and tenant-scoped relay fencing remain consistent with the existing repository evidence.
