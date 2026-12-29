# idl

The Tagline API contract, shared by the network server and the SDKs.

| Path | Content |
|---|---|
| `tagline/v1/` | Product API v1 (Thrift) |
| `tagline/admin/v1/` | Reconciler admin API |
| `tagline/internal/` | LNS ↔ `lns-join` internal API |
| `docs/` | Trace context over Thrift |
| `wiretype/` | Payload-schema spec and conformance vectors |
| `conformance/sdk/` | Admin scenarios every SDK must pass |
| `check/` | Convention checks (`make check`) |
| `scripts/sync-idl.sh` | Copies the contract into an SDK repository |

`VERSION` is the contract version. `THRIFT_VERSION` pins the Apache Thrift
compiler and runtime of clients that use Apache's. The Zig code is generated
by the `thrift` package of this repository.

The JavaScript SDK of this repository (`sdk/js`) reads these files when it is
built. SDKs in other repositories keep a copy of the contract with a SHA-256
manifest, usually in `vendor/tagline-idl/`. They write it with
`scripts/sync-idl.sh pull SOURCE DEST`, where `SOURCE` is this directory, and
check it with the copy of the script that comes along
(`vendor/tagline-idl/scripts/sync-idl.sh verify`).

The ADR numbers in the IDL comments and docs are those of the LNS
(`tagline-lns/docs/adr`), not of this repository.
