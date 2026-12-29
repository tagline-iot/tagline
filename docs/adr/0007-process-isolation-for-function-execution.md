# ADR-0007: Process isolation for function execution

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

**Status:** Proposed  
**Date:** 2026-12-12  
## Context

ADR-0006 runs handlers on worker threads inside the server, so it accepts
only trusted function authors. Its security model requires that, before any
untrusted or multi-tenant code runs, execution moves into sandboxed worker
processes. The supervisor stays outside the sandbox and must be able to kill
stuck workers. This record is that change.

What a handler in the server process could reach if it escaped QuickJS
through an engine bug:

- every tenant database file and the control database;
- the admin credentials held in memory;
- the network, including the MQTT broker connection;
- other workers' runtimes, which share the address space.

Facts the design relies on:

- QuickJS in this build has no `std`/`os` modules. A handler can only reach
  the host through `tagline:` modules, which go through the `Host`
  interface (`functions/src/host.zig`). `LocalHost` enforces grants,
  limits, tenant binding and the KV prefix; the runtime only marshals
  values. The trust boundary can therefore sit at `Host`.
- The handler, its QuickJS runtime and its CPU budget all live on one thread.
  The process needs no threads of its own.
- `unshare(CLONE_NEWUSER)` needs a single-threaded process, and some hosts
  disable unprivileged user namespaces. The server is multi-threaded.
- After seccomp is installed, glibc cannot open `/etc/localtime`, so the
  time zone must be loaded first.
- The server runs as one Unix user. A sandbox process with the same UID could
  signal or ptrace the server unless the syscall filter prevents it.

## Decision

We will run each invocation in a confined child process of the server binary
when `TAGLINE_FUNCTION_ISOLATION=process`. Thread execution stays the default
for trusted deployments and development.

**Processes.** Each pool worker owns a `Supervisor`
(`functions/src/sandbox/supervisor.zig`) with at most one child process. The
child is bound to one tenant. It is replaced when the tenant changes, after
`max_invocations` (256), and after any failure that is not the handler's
fault: a crash, a deadline kill, a protocol error, out of memory, or an
internal error. Every invocation still gets a fresh QuickJS runtime. One
process is never reused across tenants.

**Launch.** The child is started with `fork` and an immediate `execve` of
`/proc/self/exe`, using the marker argv `__tagline-function-sandbox`. A
binary that hosts sandboxes (`tagline`, `tagline-fn`) calls
`functions.sandbox.main(argv)` before anything else, before loading
configuration, opening databases or starting threads. Between `fork` and
`execve` the child makes only raw system calls:

- stdio goes to `/dev/null`, and the socketpair end goes to fd 3;
- every other descriptor is closed;
- `PR_SET_PDEATHSIG(SIGKILL)` is set, and the child checks `getppid`;
- the environment is empty.

Exec rather than plain fork means the child inherits none of the server's
heap, so it holds no credentials, database handles or other tenants' data.

**Confinement.** After exec and before it reads any input, the child
confines itself (`functions/src/sandbox/confine.zig`), in this order:

1. `tzset`.
2. rlimits: `RLIMIT_AS` 1 GiB, no core files, `RLIMIT_FSIZE` 0, 8
   descriptors.
3. New user, mount, network, IPC, UTS and cgroup namespaces. The policy is
   `optional` by default: used when the kernel allows it, and confinement
   fails when it is `required` and unavailable
   (`TAGLINE_FUNCTION_NAMESPACES`).
4. `PR_SET_NO_NEW_PRIVS`, and the process is made non-dumpable.
5. A seccomp filter:
   - **Allowed:** memory management, futex, clocks, `getrandom`, signal
     return and masking, `read`/`write` on existing descriptors, `close`,
     and exit.
   - **Refused with EACCES:** filesystem and socket calls, so libc code that
     probes files degrades instead of crashing.
   - **Killed:** everything else, including `fork`, `clone`, `execve`,
     `kill`, `ptrace` and `socket` options. A foreign architecture or an x32
     call is also killed.

It then sends a `ready` frame saying whether namespaces were applied.

**Protocol.** The child and supervisor exchange length-prefixed frames over
the socketpair (`functions/src/sandbox/protocol.zig`):

- **invoke:** request and limits, supervisor to child.
- **call/reply:** one `Host` operation and its result or host error code.
- **log:** a log line, child to supervisor.
- **done:** the outcome, child to supervisor.

The child's `RemoteHost` turns every `Host` call into a call frame. The
supervisor answers it with a `LocalHost` over the tenant store it holds, so
grants, limits, tenant binding and version resolution are enforced outside
the sandbox. Everything from the child is untrusted:

- lengths are bounded (16 MiB per frame);
- enums and error codes are validated, and trailing bytes are rejected;
- result and log sizes are bounded again on the supervisor side;
- a malformed frame kills the child.

Supervisor writes use `MSG_NOSIGNAL | MSG_DONTWAIT` with a poll deadline, so
a dead or stalled child cannot block or signal the server.

**Bytecode.** A child keeps the bytecode of the modules it compiled, at most
16 MiB. A child serves one tenant only, so no tenant can reach the cache of
another.

**Deadlines.** The child enforces the invocation's CPU and wall-clock limits
itself, as in thread mode. The supervisor's deadline covers the whole
exchange, including host calls: the timeout plus `kill_grace` (1 s). When it
expires, the child is `SIGKILL`ed and reaped, and the outcome is `timeout`. A
transaction the handler left open is rolled back by `LocalHost.finish` when
the child dies at any point.

**Fail closed.** With `process` isolation, the server runs
`sandbox.selftest` at startup. A child confines itself, checks that opening a
file and creating a socket fail with EACCES, and calls `fork`. The test passes
only if the child dies of `SIGSYS`. Otherwise the server refuses to start.
`tagline-fn sandbox-check` runs the same test.

**Out of scope:**

- cgroups: CPU shares, memory, and a pid cap beyond what seccomp's ban on
  `fork` already gives;
- a separate UID per tenant, and a pre-forked zygote;
- outbound network for functions, which ADR-0006 already excludes;
- architectures other than x86-64, ARM64 and RISC-V 64 (compile error).

## Consequences

- **Easier.** A QuickJS escape no longer reaches other tenants, the
  databases, the credentials or the network. A runaway invocation can be
  killed without touching the server. Grants are enforced in one place for
  both modes, and the same tests exercise the `Host` contract.
- **Harder.** Every host call costs a round trip over a socket, and query
  results are copied once more. A worker that changes tenant starts a new
  process (exec, dynamic loading and confinement); neither cost is
  benchmarked yet. Mixed-tenant load on
  few workers therefore respawns often. Native allocations count against
  `RLIMIT_AS` as well as QuickJS's own heap limit. Any new libc or QuickJS
  feature that needs a new system call fails as `SIGSYS` ("the function
  process was killed: it made a system call the sandbox does not allow").
  Such a feature needs a deliberate allowlist change and a rerun of the
  selftest.
- **Residual risk.**
  - Without user namespaces (the `optional` default on hosts that disable
    them), the child shares the server's UID and network namespace. It then
    relies on seccomp alone, which blocks signals, ptrace, sockets and file
    access.
  - The kernel attack surface of the allowed calls remains.
  - Memory is bounded per process, not per tenant.

  An independent review of the allowlist and the protocol decoder is still
  required before admitting untrusted tenants, as ADR-0006 asks.
- **Revisit** when:
  - mixed-tenant respawn cost shows up in latency: consider per-tenant
    process pools or a zygote;
  - functions need outbound network: an egress proxy through the supervisor,
    never sockets in the sandbox;
  - multi-tenant deployments need fair CPU or memory shares: cgroups v2.
