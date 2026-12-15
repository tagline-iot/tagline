# Implementation slice: link-actions-docs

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

Document the delete rules for function authors and show them in the example; propose ADR-0015 for acceptance.

## Requirement IDs

ADR-0015 Consequences, slice 3

## Scope and source of truth

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-0015 Consequences | [ADR-0015 Consequences](../../../adr/0015-bounded-ondelete-nullify-and-cascade-through-the-outbox.md#consequences) | `docs/reference/functions-document-references.md`, `functions/examples/blog.js`, `functions/examples/deploy.sh`, `functions/examples/blog-smoke.sh`, ADR-0015. | The example deploys and its smoke script passes against a running server: deleting a post removes its comments (cascade), and deleting a tag removes it from posts (nullify). | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. |

## Scope

### Included

- The four rules in the reference page, with eventual consistency, the conflict check and the errors.
- Comments with `postId` cascading in the example; tags nullified.
- ADR-0015 status and implementation notes.

### Excluded

- New runtime behavior.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd kvstore && zig build test`; `cd functions && zig build test`; `make tagline-host-ci`. | Not run yet. |
| Documentation | always | `dokku check --format json` | Not run yet. |

## State

- Status: `planned`
- Owner review: `pending`
- Last workflow result: `none`
- Starts after: `link-actions-relay`.

## Failure, restart, and resource cases

- See [ADR-0015](../../../adr/0015-bounded-ondelete-nullify-and-cascade-through-the-outbox.md#the-batches).

## Slice sizing

Small: documentation and an example.
