# Port management and connector contracts

<!-- docs-nav:start -->
[Docs](../../../../README.md) · [All contents](../../../../CONTENTS.md) · [Section index](../README.md)
<!-- docs-nav:end -->

**What to build:** A compatible management surface with authentication, scopes, tenant administration, bounded pagination, revisions, audit and redaction behavior, webhook configuration, and durable connector delivery.

**Blocked by:** z5-complete-radio-path

## Acceptance criteria

- [ ] The OpenAPI and response fixtures match accepted Lua behavior for authentication, authorization, tenant administration, gateway/device/session management, pagination, revision conflicts, validation errors, and not-found behavior.
- [ ] The authorization matrix proves tenant isolation and scope enforcement for every management operation; unauthorized requests do not reveal tenant, device, credential, or session data.
- [ ] Audit records preserve required actor, tenant, operation, and outcome information while redacting credentials, root keys, session keys, and sensitive payloads.
- [ ] Webhook or connector success is reported only after the transport acknowledgement required by its contract; failures, stalls, retries, dead letters, and duplicate deliveries preserve stable event identity.
- [ ] Management mutations and required connector events use the durable transaction boundary; retrying a command does not duplicate the logical mutation or event.
- [ ] Contract tests compare Zig responses and connector effects with Lua fixtures; every deliberate API or retry deviation is approved and recorded.
- [ ] The ticket does not claim UI parity unless an existing accepted UI contract is explicitly added to the parity ledger.

## Out of scope

Radio protocol changes, actor ownership redesign, deployment packaging, target qualification, physical boot tests, and production cutover.
