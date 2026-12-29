//! The tagline functions runtime: Lambda-style handlers on QuickJS with
//! tenant data in SQLite (ADR-0006).
//!
//! - `runtime` invokes one handler on the calling thread.
//! - `pool` runs invocations on a bounded set of worker threads.
//! - `manifest` validates what a function may do.
//! - `envelope` is the outbox payload of an asynchronous invocation.
//! - `host` is what handlers can reach: tenant data and events.
//! - `sandbox` runs invocations in confined child processes.
//! - `worker` validates the specs of workers that feed functions (ADR-0008).
//! - `cron` parses the schedules of cron workers.
//! - `crypto` is `tagline:crypto`: hashes, passwords and JWT signatures.
//! - `key_sets` fetches and caches JSON Web Key Sets for token checks.
//! - `htmx_assets` holds the htmx files the server serves to pages.
//! - `trace` links invocations into traces (W3C `traceparent`).
//! - `debug` debugs one run over the DevTools protocol (ADR-0013).
//! - `bundle` holds a function made of several files (ADR-0006 Bundles).
//! - `module_cache` keeps the compiled modules of functions that ran.

pub const runtime = @import("runtime.zig");
pub const pool = @import("pool.zig");
pub const manifest = @import("manifest.zig");
pub const envelope = @import("envelope.zig");
pub const host = @import("host.zig");
pub const sandbox = @import("sandbox.zig");
pub const worker = @import("worker.zig");
pub const cron = @import("cron.zig");
pub const crypto = @import("crypto.zig");
pub const key_sets = @import("key_sets.zig");
pub const htmx_assets = @import("htmx_assets.zig");
pub const trace = @import("trace.zig");
pub const redact = @import("redact.zig");
pub const trace_host = @import("trace_host.zig");
pub const debug = @import("debug.zig");
pub const bundle = @import("bundle.zig");
pub const module_cache = @import("module_cache.zig");

pub const Request = runtime.Request;
pub const Outcome = runtime.Outcome;
pub const FailureKind = runtime.FailureKind;
pub const Pool = pool.Pool;
pub const Job = pool.Job;
pub const Manifest = manifest.Manifest;

test {
    _ = runtime;
    _ = pool;
    _ = manifest;
    _ = envelope;
    _ = host;
    _ = sandbox;
    _ = worker;
    _ = cron;
    _ = crypto;
    _ = key_sets;
    _ = htmx_assets;
    _ = trace;
    _ = redact;
    _ = trace_host;
    _ = debug;
    _ = bundle;
    _ = module_cache;
}
