# Implementation slice: link-actions-relay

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
- [Failure, restart, and resource cases](#failure-restart-and-resource-cases)
- [Slice sizing](#slice-sizing)

</details>
<!-- docs-nav:end -->

## Objective

The tenant runtime runs the batches: it gives the store its outbox tenant, routes `links:on-delete` events to a handler that runs one batch and enqueues the next, and HTTP and functions accept the new rules and errors.

## Requirement IDs

ADR-0015 The batches, slice 2

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0015 The batches | [ADR-0015 The batches](../../../adr/0015-bounded-ondelete-nullify-and-cascade-through-the-outbox.md#the-batches) | `src/app/functions/service.zig` (the store's tenant, the relay route, the batch handler), `src/app/http/impl/data_handler.zig`, `src/app/http/api_metadata.zig`, `functions/src/host.zig`, `functions/src/runtime.zig`, tests beside them. | Host: a delete through HTTP and through a function enqueues the event; the relay runs the batches until no reference remains, with continuation events for more than one batch; a chain of cascades; a recreated target stops the work; a failing batch is retried; `PUT /api/links` accepts `nullify` and `cascade` and answers 409 `link_conflict`. Functions: `LinkActionsUnavailable` is `failed-precondition` in `tagline-fn run --data`. A live check on a running server. | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- `TenantRuntime` sets the store's outbox tenant and wakes the relay after deletes.
- The `links:` destination in the relay transport; one batch per delivery; logs with counts.
- HTTP rules and errors; the function error codes; `/openapi.json` summaries.

### Excluded

- Documentation beyond the ADR (link-actions-docs).

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. | Passed: kvstore 33 tests, functions 115 and 14 CLI tests, host CI exit 0. Checked:<br>- host: with two writes per batch, deleting a tag nullifies it in posts and deleting a post cascades to its five comments in three parts and on to a reply through a second link, every part a delivered outbox event; a function's delete, run from the outbox on a pool worker's store, queues the work and its session is removed; `PUT /api/links` accepts `cascade` and `nullify`, lists them, and answers 409 `link_conflict`;<br>- functions: a delete needing the work on a host without an outbox tenant fails with `failed-precondition` and the document stays;<br>- on a running server: 250 comments cascaded in three batches of 100, 100 and 50, each logged as `link_actions`; a tag nullified in two posts; the conflicting restrict link refused with 409.<br>Not tested: a failing batch retried (no fault can be injected into the relay's store); the recreated target is covered in kvstore. |
| Documentation | always | `dokku check --format json` | Passed: no new issues (465, the baseline). |

## State

- Status: `implemented`
- Owner review: `pending`
- Last workflow result: `pass`
- Starts after: `link-actions-store`.

## Failure, restart, and resource cases

- See [ADR-0015](../../../adr/0015-bounded-ondelete-nullify-and-cascade-through-the-outbox.md#the-batches).

## Slice sizing

Medium: host wiring and tests.
