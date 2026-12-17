# Decision records

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md)
<!-- docs-nav:end -->

One numbered record per significant decision: the context, the decision, and
its consequences. Records are not rewritten. When a decision changes, write a
new record that supersedes the old one; the old one is only marked.

Add one with `dokku adr new "Title"`. Replace one with
`dokku adr supersede <number> "Title"`.

## Records

<!-- adr-index:start -->
| ADR | Status | Decision |
| --- | --- | --- |
| [ADR-0001](0001-keep-project-knowledge-in-markdown.md) | Accepted | Keep project knowledge in Markdown under docs/ |
| [ADR-0002](0002-sqlite-kvstore.md) | Proposed | Shared SQLite Key-Value Storage Engine for Zig, LoRaWAN, MQTT, and QuickJS |
| [ADR-0003](0003-transactional-outbox.md) | Proposed | Transactional Outbox for Zig Key-Value Storage |
| [ADR-0004](0004-pigeon-lns-zig-rewrite.md) | Superseded by [ADR-0017](0017-lns-zig-rewrite-from-the-ocaml-implementation.md) | Pigeon LNS Zig Rewrite |
| [ADR-0005](0005-document-collections-and-change-feed-on-sqlite.md) | Proposed | Document collections and change feed on SQLite |
| [ADR-0006](0006-functions-runtime-lambda-style-handlers-on-quickjs-and-sqlite.md) | Proposed | Functions runtime: Lambda-style handlers on QuickJS and SQLite |
| [ADR-0007](0007-process-isolation-for-function-execution.md) | Proposed | Process isolation for function execution |
| [ADR-0008](0008-workers-managed-sources-feeding-functions.md) | Proposed | Workers: managed sources feeding functions |
| [ADR-0009](0009-streams-sse-and-websocket-fan-out-from-functions.md) | Proposed | Streams: SSE and WebSocket fan-out from functions |
| [ADR-0010](0010-htmx-pages-from-functions.md) | Proposed | htmx pages from functions |
| [ADR-0011](0011-static-assets-per-tenant.md) | Proposed | Static assets per tenant |
| [ADR-0012](0012-observability-for-functions-and-workers.md) | Proposed | Observability for functions and workers |
| [ADR-0013](0013-debugger-for-functions-workers-and-jobs.md) | Proposed | Debugger for functions, workers and jobs |
| [ADR-0014](0014-document-references-between-collections.md) | Accepted | Document references between collections |
| [ADR-0015](0015-bounded-ondelete-nullify-and-cascade-through-the-outbox.md) | Accepted | Bounded onDelete nullify and cascade through the outbox |
| [ADR-0016](0016-workflows-declared-state-machines-over-functions.md) | Proposed | Workflows: declared state machines over functions |
| [ADR-0017](0017-lns-zig-rewrite-from-the-ocaml-implementation.md) | Accepted | LNS Zig rewrite from the OCaml implementation |
<!-- adr-index:end -->
