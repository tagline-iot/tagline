# Slices

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

Slices waiting to run. Each line is one slice: `- <id>: <objective> [<requirements>]`,
with `(after: <id>)` for the slice it builds on. Run them with `slicer queue docs/plans/SLICES.md`.
Add one with `dokku scaffold slice`; each slice's ticket is in `plans/slices/`.

- z1-transactional-outbox: Establish bounded same-connection transactional outbox behavior for the Pigeon-ready application shell, including durable event identity, claim and lease fencing, retry/dead-letter transitions, retention and restart recovery without network I/O in write transactions. Acceptance: Focused host tests prove business state and outbox payload commit or roll back atomically on one SQLite connection, and relay tests prove bounded claims, lease expiry fencing, retries, dead-lettering, retention, and restart recovery; make tagline-host-ci and dokku check pass.. [ADR-0004 §Z1,ADR-0003,LUA-OUTBOX,FIX-DURABLE,FIX-TENANTS]
