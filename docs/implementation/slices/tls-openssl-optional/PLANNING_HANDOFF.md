RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-06.

## Changed paths

- `docs/implementation/slices/tls-openssl-optional/slice.md`
- `docs/implementation/slices/tls-openssl-optional/PLANNING_HANDOFF.md`

## Requirement mapping

- `TLS-OPENSSL-OPTIONAL-1`: The user requests that TLS be enabled only when
  OpenSSL exists. The existing MQTT TLS contract supplies the safety invariant:
  an unavailable OpenSSL dependency must not silently turn a requested TLS
  listener into plaintext. Planned owners are `build.zig`,
  `src/cshim/lw_uv.{c,h}`, `src/lib/{uv.zig,tcp/tcp.zig}`, and the application
  configuration/startup modules. Planned tests cover the normal OpenSSL build,
  a deterministic no-OpenSSL build, plaintext fallback without TLS paths, and
  explicit failure when TLS paths are configured without the capability.
  Acceptance is dual-mode build/test evidence plus the full host CI and docs
  check.

## Commands and results

- `sed -n '1,520p' AGENTS.md`: passed; repository boundaries, lifecycle rules,
  verification commands, and slice role constraints were read.
- `sed -n '1,220p' docs/README.md` and `sed -n '1,220p' docs/memory/README.md`:
  passed; documentation routing and the empty memory index were read.
- `sed -n '1,260p' /Users/viktornareiko/Code/side/tagline/.agents/skills/dokku/SKILL.md`:
  passed; required search/check workflow was read.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'TLS OpenSSL mqtt native tls ssl openssl'`:
  passed; it identified `docs/plans/mqtt-native-tls-contract.md` as the
  authoritative existing TLS contract.
- `sed -n '1,260p' docs/plans/mqtt-native-tls-contract.md`: passed; confirmed
  OpenSSL as the TLS dependency and the no-silent-plaintext-downgrade risk.
- `sed` of the prior `mqtt-native-tls` slice plan and all available handoffs:
  passed; confirmed the current implementation unconditionally includes
  OpenSSL and links `ssl`/`crypto`, and that the prior slice intentionally did
  not test a missing-OpenSSL environment.
- `rg -n -i 'openssl|tls|mqtt|listenIp4Tls|tls_cert|tls_key|TAGLINE_TLS' build.zig src tests Makefile docs/plans/mqtt-native-tls-contract.md`:
  passed; located the build, C shim, Zig transport, configuration, server, and
  integration-test ownership points.
- `git diff HEAD -- build.zig src/cshim/lw_uv.c src/cshim/lw_uv.h src/lib/uv.zig src/lib/tcp/tcp.zig`:
  passed; verified the current branch's TLS changes add unconditional
  OpenSSL headers and `ssl`/`crypto` system links.
- `git status --short --branch`, `git branch --show-current`, and
  `git worktree list`: passed; observed branch `feat/mqtt-native-tls`, existing
  user changes from the preceding slice, and the requested worktree.
- `openssl version`: not run; exact host availability was inferred from the
  prior slice's recorded integration evidence, not independently claimed as a
  planning result.

## Findings

- The slice is appropriately scoped as one coupled build/transport capability
  change; no split is proposed.
- The current build calls `mod.linkSystemLibrary("ssl", .{})` and
  `mod.linkSystemLibrary("crypto", .{})` unconditionally, and
  `src/cshim/lw_uv.c` unconditionally includes `<openssl/ssl.h>`. This is the
  concrete gap addressed by the objective.
- Existing contract language already rules out silent plaintext fallback when
  TLS is requested, so the plan makes that behavior explicit rather than
  inventing a downgrade policy.
- No application protocol or HTTP changes are authorized; HTTP is a regression
  surface for the no-OpenSSL build.

## Limitations

- No implementation, tests, or full project checks were run because this role
  is planning-only.
- The precise OpenSSL detection mechanism and stable unavailable-feature error
  remain implementation choices; the plan requires the coding role to make
  them deterministic and record the observed behavior.
- The current repository has no pre-existing documented no-OpenSSL build
  command, so the coding role must establish one without editing outside the
  slice's intended code/tests/docs scope.
- The UI test gate does not apply because no `ui/` paths are in scope.

## Next handoff

The coding role should implement the dual-mode capability in the planned build
and transport boundaries, preserve the existing TLS and plaintext behavior,
choose and document the explicit unavailable-OpenSSL error, add a deterministic
no-OpenSSL test path, and update the contract only if its supported-build
wording needs to reflect the optional dependency. It must run both focused
availability modes, `make tagline-host-ci`, the TLS integration, and
`dokku check --format json`, then report exact commands and outputs.
