# tagline-idl

The Tagline API contract, shared by the network server and the SDKs
(ADR-0021).

| Path | Content |
|---|---|
| `tagline/v1/` | Product API v1 (Thrift) |
| `tagline/admin/v1/` | Reconciler admin API |
| `tagline/internal/` | LNS ↔ `lns-join` internal API |
| `docs/` | Thrift-to-REST mapping and trace context |
| `wiretype/` | Payload-schema spec and conformance vectors |
| `conformance/sdk/` | Admin scenarios every SDK must pass |
| `check/` | Convention checks (`make check`) |
| `reference/` | Pigeon OpenAPI snapshot used by the mapping check |

`VERSION` is the contract version. `THRIFT_VERSION` pins the Apache Thrift
compiler and runtime that every generated client and server must use.
Consumers in other repositories keep a copy of a tagged release with a
SHA-256 manifest (for example `vendor/tagline-idl/`), not a submodule. They write
it with this release's `scripts/sync-idl.sh pull SOURCE DEST`, which is
vendored too, and check it with the vendored copy
(`vendor/tagline-idl/scripts/sync-idl.sh verify`).
