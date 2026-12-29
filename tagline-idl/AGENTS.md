# tagline-idl agent rules

- This directory is the API contract (ADR-0006 §9–§10, ADR-0021). It
  holds only schema, documentation and language-neutral fixtures. There
  is no code generator or language runtime here: generators live with
  their consumers.
- Never reuse or renumber a field ID. Use only the IDL subset of
  ADR-0006 §9.2. Changes are additive within a major version.
- `make check` must pass. It needs POSIX `sh` and `awk` only. Add a
  negative case to `check/negative_cases.txt` for every new rule.
- Every new operation gets a row in `docs/thrift-mapping.md`.
- Wiretype vectors (`wiretype/vectors/`) are normative: every
  implementation must pass them. Changing a vector changes the contract.
- Bump `VERSION` (semantic versioning) in the change that alters the
  contract. Consumers update their vendored copy explicitly.
- `THRIFT_VERSION` pins the Thrift compiler and runtime of every consumer;
  changing it is a contract change. `scripts/sync-idl.sh` (POSIX `sh`) is
  vendored by every consumer: keep it backward compatible with existing
  `MANIFEST` files.
- Do not add references to files outside this directory.
