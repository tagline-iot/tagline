//! The services an invocation uses: KV, documents, events and transactions.
//!
//! `Host` is an interface so the same runtime code runs in two places:
//!
//! - in-process, with a `LocalHost` over the tenant's `kvstore.Store`;
//! - in a sandbox process, with `sandbox.RemoteHost`, which forwards every
//!   call to a `LocalHost` in the supervisor.
//!
//! `LocalHost` is the enforcement point: grants, the KV namespace, the
//! tenant binding and publish limits are checked here, outside the sandbox.
//! The runtime checks nothing a compromised sandbox could skip to gain
//! access.

const std = @import("std");
const os = @import("os");
const unixMs = @import("clock.zig").unixMs;
const quickjs = @import("quickjs");
const kvstore = @import("kvstore");
const envelope = @import("envelope.zig");
const manifest_mod = @import("manifest.zig");

const documents = kvstore.documents;

pub const Limits = struct {
    memory_bytes: usize = 32 * 1024 * 1024,
    stack_bytes: usize = 1024 * 1024,
    /// CPU time for each execution step (the handler call and each job).
    cpu_time_ns: ?u64 = 100 * std.time.ns_per_ms,
    /// Wall-clock bound on the whole invocation.
    timeout_ns: u64 = 5 * std.time.ns_per_s,
    max_source_bytes: usize = 1024 * 1024,
    max_event_bytes: usize = 1024 * 1024,
    max_result_bytes: usize = 1024 * 1024,
    max_log_bytes: usize = 64 * 1024,
    /// Lines below this `LogLevel` (its number: 0 debug .. 3 error) are
    /// dropped before they are formatted (ADR-0012).
    min_log_level: u8 = 0,
    max_published_events: usize = 64,
    max_key_bytes: usize = 1024,
    max_value_bytes: usize = 256 * 1024,
    max_payload_bytes: usize = 256 * 1024,
    max_scan_limit: usize = 1000,
    documents: documents.Limits = .{ .max_document_bytes = 256 * 1024 },
};

pub const CollectionGrant = struct {
    /// A collection name, or `*` for every collection.
    collection: []const u8,
    read: bool = false,
    write: bool = false,
};

pub const Grants = struct {
    kv_read: bool = false,
    kv_write: bool = false,
    /// Destinations `publish` may target; `stream:<prefix>*` covers channels
    /// by prefix (`manifest.publishGrantCovers`).
    publish: []const []const u8 = &.{},
    documents: []const CollectionGrant = &.{},
    /// Tenant secrets the function may read, by name.
    secrets: []const []const u8 = &.{},
    /// JWKS URLs the function may fetch keys from, matched exactly.
    key_sets: []const []const u8 = &.{},
    /// Workflows the function may start runs of, by name.
    workflows: []const []const u8 = &.{},

    pub fn allowsWorkflow(self: Grants, name: []const u8) bool {
        for (self.workflows) |granted| if (std.mem.eql(u8, granted, name)) return true;
        return false;
    }

    pub fn allowsSecret(self: Grants, name: []const u8) bool {
        for (self.secrets) |granted| if (std.mem.eql(u8, granted, name)) return true;
        return false;
    }

    pub fn allowsKeySet(self: Grants, uri: []const u8) bool {
        for (self.key_sets) |granted| if (std.mem.eql(u8, granted, uri)) return true;
        return false;
    }

    pub fn allowsPublish(self: Grants, destination: []const u8) bool {
        for (self.publish) |granted| if (manifest_mod.publishGrantCovers(granted, destination)) return true;
        return false;
    }

    pub fn allowsDocuments(self: Grants, collection: []const u8, write: bool) bool {
        for (self.documents) |grant| {
            if (!std.mem.eql(u8, grant.collection, collection) and !std.mem.eql(u8, grant.collection, "*")) continue;
            if (if (write) grant.write else grant.read) return true;
        }
        return false;
    }
};

/// Resolves the active version of another function of the same tenant, so
/// a `function:<name>` event pins the version at enqueue time.
pub const FunctionResolver = struct {
    context: ?*anyopaque = null,
    resolve: *const fn (context: ?*anyopaque, tenant: []const u8, name: []const u8) ?i64,
};

pub const max_secret_name_bytes = 64;
/// The most bytes a secret value may have.
pub const max_secret_value_bytes = 16 * 1024;

/// A secret name: 1-64 of `A-Z a-z 0-9 _ - .`, starting with a letter or digit.
pub fn validSecretName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_secret_name_bytes or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    return true;
}

/// Reads tenant secrets; the server keeps them outside the tenant store.
pub const SecretSource = struct {
    context: ?*anyopaque = null,
    /// The secret's value, owned by the caller; null when it is not set.
    get: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, tenant: []const u8, name: []const u8) error{ OutOfMemory, Storage }!?[]u8,
};

/// Signs stream tokens (ADR-0009) for pages a function serves (ADR-0010).
/// The signing key stays with the source, outside the sandbox.
pub const StreamTokenSource = struct {
    context: ?*anyopaque = null,
    /// A token for `channels` of `tenant`, valid for `ttl_ms`, owned by the
    /// caller. Channels and the TTL are already checked.
    issue: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, tenant: []const u8, channels: []const []const u8, ttl_ms: i64, send: bool) error{ OutOfMemory, InvalidStreamToken }![]u8,
};

/// Knows who is connected to a tenant's stream channels (ADR-0009).
pub const StreamSubscriberSource = struct {
    context: ?*anyopaque = null,
    /// A JSON object with the number of open streams of each channel that
    /// has any and that `pattern` (a name or `<prefix>*`) covers. Owned by the
    /// caller. The pattern is already checked.
    list: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, tenant: []const u8, pattern: []const u8) error{OutOfMemory}![]u8,
};

/// Answers whether a tenant has a workflow (ADR-0016); the definitions
/// stay with the server.
pub const WorkflowSource = struct {
    context: ?*anyopaque = null,
    exists: *const fn (context: ?*anyopaque, tenant: []const u8, name: []const u8) error{Storage}!bool,
};

/// The most bytes of a run's input (ADR-0016 Runs).
pub const max_workflow_input_bytes = 256 * 1024;
pub const max_run_id_bytes = 64;
/// Steps of workflow runs go to `workflow:<name>`; a start from a function
/// is an event of this type there, which the server turns into the run.
pub const workflow_start_event_type = "workflow.start";

/// A run ID given by a caller: 1-64 letters, digits, `-`, `_` or `.`.
pub fn validRunId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_run_id_bytes) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

/// The most channels one stream token may name.
pub const max_stream_token_channels = 16;
/// Stream token lifetimes: 1 s to a day, an hour by default (ADR-0009).
pub const min_stream_token_ttl_ms: i64 = 1000;
pub const max_stream_token_ttl_ms: i64 = 24 * 60 * 60_000;
pub const default_stream_token_ttl_ms: i64 = 60 * 60_000;

/// Fetches JSON Web Key Sets (RFC 7517) for verifying tokens, with caching.
pub const KeySetSource = struct {
    context: ?*anyopaque = null,
    /// The key set at `uri` as JSON, owned by the caller. `refresh` asks
    /// for a copy newer than the cached one, for a key ID it lacks; the
    /// source may rate-limit refreshes and return the cached copy.
    fetch: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, uri: []const u8, refresh: bool) error{ OutOfMemory, KeySetUnavailable }![]u8,
};

pub const Error = error{
    OutOfMemory,
    /// The invocation has no tenant store.
    NoStore,
    KvReadDenied,
    KvWriteDenied,
    PublishDenied,
    DocumentReadDenied,
    DocumentWriteDenied,
    InvalidKey,
    KeyTooLarge,
    ValueTooLarge,
    PayloadTooLarge,
    InvalidDestination,
    InvalidEventType,
    TooManyEvents,
    UnknownFunction,
    FunctionDestinationsUnavailable,
    NestedTransaction,
    NoTransaction,
    /// A write inside the transaction failed and it was rolled back.
    TransactionFailed,
    NotAnInteger,
    CounterOverflow,
    InvalidLimit,
    NotFound,
    AlreadyExists,
    Conflict,
    InvalidCollection,
    InvalidDocumentId,
    InvalidDocument,
    DocumentTooLarge,
    InvalidQuery,
    InvalidField,
    InvalidCursor,
    QueryTooExpensive,
    IndexRequired,
    /// More ids than one `docGetMany` reads.
    TooManyIds,
    /// A delete of a document a `restrict` link still refers to.
    Referenced,
    /// An include without `from` on a field with no declared link.
    UnknownLink,
    /// A delete whose nullify or cascade work this host cannot queue, as
    /// in `tagline-fn run --data` (ADR-0015).
    LinkActionsUnavailable,
    Busy,
    Storage,
    /// The connection to the supervisor failed (sandbox only).
    HostUnavailable,
    /// A stream event payload that is not UTF-8 text.
    InvalidPayload,
    SecretDenied,
    /// No secret source is configured (secrets need the server).
    SecretsUnavailable,
    KeySetDenied,
    /// The key set could not be fetched, or is not a JSON Web Key Set.
    KeySetUnavailable,
    /// A stream token request with a bad channel list or lifetime.
    InvalidStreamToken,
    InvalidStreamPattern,
    StreamSubscribersUnavailable,
    /// No stream token source is configured (tokens need the server).
    StreamTokensUnavailable,
    WorkflowDenied,
    WorkflowNotFound,
    /// No workflow source is configured (workflows need the server).
    WorkflowsUnavailable,
    InvalidRunId,
};

/// The tag byte of a stored KV value.
pub const ValueTag = struct {
    pub const json = 1;
    pub const bytes = 2;
};

pub const ScanEntry = struct {
    /// The script's key, without the namespace prefix.
    key: []u8,
    /// The tagged stored value.
    value: []u8,
};

pub fn freeScan(allocator: std.mem.Allocator, entries: []ScanEntry) void {
    for (entries) |entry| {
        allocator.free(entry.key);
        allocator.free(entry.value);
    }
    allocator.free(entries);
}

/// An event payload. `json` is always the JSON encoding of the script's
/// value; `raw` holds its bytes when it was a string or a Uint8Array.
/// Function destinations receive `json`; other destinations `raw` when set.
pub const Payload = struct {
    json: []const u8,
    raw: ?[]const u8 = null,
};

/// What a host call is counted as (ADR-0012 Host-call timings).
pub const CallKind = enum { kv, transactions, documents, publish, secrets, keys, streams, passwords, workflows };

/// Host calls counted and timed by kind. Calls that fail are counted too.
pub const CallTimings = struct {
    calls: [kinds]u32 = @splat(0),
    ns: [kinds]u64 = @splat(0),

    pub const kinds = std.enums.values(CallKind).len;

    pub fn add(self: *CallTimings, kind: CallKind, ns: u64) void {
        const i = @backingInt(kind);
        self.calls[i] +|= 1;
        self.ns[i] +|= ns;
    }

    pub fn totalCalls(self: CallTimings) u64 {
        var total: u64 = 0;
        for (self.calls) |calls| total += calls;
        return total;
    }

    pub fn totalNs(self: CallTimings) u64 {
        var total: u64 = 0;
        for (self.ns) |ns| total +|= ns;
        return total;
    }

    /// Starts timing one call; `end` adds it. With no timings, does nothing.
    pub fn start(self: ?*CallTimings, kind: CallKind) Call {
        return .{ .timings = self, .kind = kind, .started = if (self != null) quickjs.monotonicNs() else 0 };
    }

    pub const Call = struct {
        timings: ?*CallTimings,
        kind: CallKind,
        started: u64,

        pub fn end(self: Call) void {
            const timings = self.timings orelse return;
            timings.add(self.kind, quickjs.monotonicNs() -| self.started);
        }
    };
};

pub const Host = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    /// Where calls are counted and timed, when set.
    timings: ?*CallTimings = null,

    pub const VTable = struct {
        kv_get: *const fn (*anyopaque, std.mem.Allocator, []const u8) Error!?[]u8,
        kv_put: *const fn (*anyopaque, []const u8, []const u8) Error!void,
        kv_delete: *const fn (*anyopaque, []const u8) Error!bool,
        kv_increment: *const fn (*anyopaque, []const u8, i64) Error!i64,
        kv_scan: *const fn (*anyopaque, std.mem.Allocator, []const u8, usize) Error![]ScanEntry,
        publish: *const fn (*anyopaque, []const u8, []const u8, Payload) Error![32]u8,
        begin: *const fn (*anyopaque) Error!void,
        commit: *const fn (*anyopaque) Error!void,
        rollback: *const fn (*anyopaque) void,
        doc_get: *const fn (*anyopaque, std.mem.Allocator, []const u8, []const u8, []const u8) Error!?[]u8,
        doc_write: *const fn (*anyopaque, documents.WriteOp) Error!?documents.Write,
        doc_query: *const fn (*anyopaque, std.mem.Allocator, []const u8, []const u8) Error![]u8,
        doc_get_many: *const fn (*anyopaque, std.mem.Allocator, []const u8, []const u8) Error![]u8,
        secret_get: *const fn (*anyopaque, std.mem.Allocator, []const u8) Error!?[]u8,
        key_set: *const fn (*anyopaque, std.mem.Allocator, []const u8, bool) Error![]u8,
        stream_token: *const fn (*anyopaque, std.mem.Allocator, []const u8, i64, bool) Error![]u8,
        stream_subscribers: *const fn (*anyopaque, std.mem.Allocator, []const u8) Error![]u8,
        workflow_start: *const fn (*anyopaque, []const u8, []const u8, []const u8) Error!void,
    };

    /// The tagged value under `key`, owned by the caller.
    pub fn kvGet(self: Host, allocator: std.mem.Allocator, key: []const u8) Error!?[]u8 {
        const call = CallTimings.start(self.timings, .kv);
        defer call.end();
        return self.vtable.kv_get(self.ptr, allocator, key);
    }
    pub fn kvPut(self: Host, key: []const u8, value: []const u8) Error!void {
        const call = CallTimings.start(self.timings, .kv);
        defer call.end();
        return self.vtable.kv_put(self.ptr, key, value);
    }
    pub fn kvDelete(self: Host, key: []const u8) Error!bool {
        const call = CallTimings.start(self.timings, .kv);
        defer call.end();
        return self.vtable.kv_delete(self.ptr, key);
    }
    /// Add `by` to the JSON integer under `key` (0 when missing).
    pub fn kvIncrement(self: Host, key: []const u8, by: i64) Error!i64 {
        const call = CallTimings.start(self.timings, .kv);
        defer call.end();
        return self.vtable.kv_increment(self.ptr, key, by);
    }
    /// Entries whose key starts with `prefix`; free with `freeScan`.
    pub fn kvScan(self: Host, allocator: std.mem.Allocator, prefix: []const u8, limit: usize) Error![]ScanEntry {
        const call = CallTimings.start(self.timings, .kv);
        defer call.end();
        return self.vtable.kv_scan(self.ptr, allocator, prefix, limit);
    }
    /// Enqueue an outbox event; returns its event ID.
    pub fn publish(self: Host, destination: []const u8, event_type: []const u8, payload: Payload) Error![32]u8 {
        const call = CallTimings.start(self.timings, .publish);
        defer call.end();
        return self.vtable.publish(self.ptr, destination, event_type, payload);
    }
    /// Start a write transaction: calls until `commit` or `rollback` join it.
    pub fn begin(self: Host) Error!void {
        const call = CallTimings.start(self.timings, .transactions);
        defer call.end();
        return self.vtable.begin(self.ptr);
    }
    pub fn commit(self: Host) Error!void {
        const call = CallTimings.start(self.timings, .transactions);
        defer call.end();
        return self.vtable.commit(self.ptr);
    }
    pub fn rollback(self: Host) void {
        const call = CallTimings.start(self.timings, .transactions);
        defer call.end();
        self.vtable.rollback(self.ptr);
    }
    /// `{"id","data","version","createdAtMs","updatedAtMs"}` as JSON.
    /// With `include_json` (a JSON include list, or "" for none), the
    /// document also has `"included": {collection: {id: document}}`.
    pub fn docGet(self: Host, allocator: std.mem.Allocator, collection: []const u8, id: []const u8, include_json: []const u8) Error!?[]u8 {
        const call = CallTimings.start(self.timings, .documents);
        defer call.end();
        return self.vtable.doc_get(self.ptr, allocator, collection, id, include_json);
    }
    pub fn docWrite(self: Host, op: documents.WriteOp) Error!?documents.Write {
        const call = CallTimings.start(self.timings, .documents);
        defer call.end();
        return self.vtable.doc_write(self.ptr, op);
    }
    /// Run a JSON query spec; returns `{"docs":[...],"cursor":...}` as JSON,
    /// with `"included"` when the spec has includes.
    pub fn docQuery(self: Host, allocator: std.mem.Allocator, collection: []const u8, spec_json: []const u8) Error![]u8 {
        const call = CallTimings.start(self.timings, .documents);
        defer call.end();
        return self.vtable.doc_query(self.ptr, allocator, collection, spec_json);
    }
    /// The documents with the ids in `ids_json` (a JSON array of strings),
    /// in that order, as a JSON array of documents and nulls.
    pub fn docGetMany(self: Host, allocator: std.mem.Allocator, collection: []const u8, ids_json: []const u8) Error![]u8 {
        const call = CallTimings.start(self.timings, .documents);
        defer call.end();
        return self.vtable.doc_get_many(self.ptr, allocator, collection, ids_json);
    }
    /// A granted tenant secret, owned by the caller; null when not set.
    pub fn secretGet(self: Host, allocator: std.mem.Allocator, name: []const u8) Error!?[]u8 {
        const call = CallTimings.start(self.timings, .secrets);
        defer call.end();
        return self.vtable.secret_get(self.ptr, allocator, name);
    }
    /// A granted JSON Web Key Set, owned by the caller.
    pub fn keySet(self: Host, allocator: std.mem.Allocator, uri: []const u8, refresh: bool) Error![]u8 {
        const call = CallTimings.start(self.timings, .keys);
        defer call.end();
        return self.vtable.key_set(self.ptr, allocator, uri, refresh);
    }
    /// A stream token for the comma-separated `channels` of the invoking
    /// tenant, owned by the caller. Each channel needs a `stream:<channel>`
    /// publish grant.
    pub fn streamToken(self: Host, allocator: std.mem.Allocator, channels: []const u8, ttl_ms: i64, send: bool) Error![]u8 {
        const call = CallTimings.start(self.timings, .streams);
        defer call.end();
        return self.vtable.stream_token(self.ptr, allocator, channels, ttl_ms, send);
    }
    /// The open streams of the channels `pattern` covers, as a JSON object
    /// (`StreamSubscriberSource`), owned by the caller. Needs a publish grant
    /// for all of them.
    pub fn streamSubscribers(self: Host, allocator: std.mem.Allocator, pattern: []const u8) Error![]u8 {
        const call = CallTimings.start(self.timings, .streams);
        defer call.end();
        return self.vtable.stream_subscribers(self.ptr, allocator, pattern);
    }
    /// Start a run `run_id` of the workflow `name` with `input_json`: an
    /// event the server turns into the run. In a transaction, the run
    /// starts if and only if the transaction commits.
    pub fn workflowStart(self: Host, name: []const u8, run_id: []const u8, input_json: []const u8) Error!void {
        const call = CallTimings.start(self.timings, .workflows);
        defer call.end();
        return self.vtable.workflow_start(self.ptr, name, run_id, input_json);
    }
};

/// The key prefix of the function KV namespace in a tenant store.
pub const kv_prefix = "fn.kv/";

/// Serves an invocation from a tenant store owned by the calling thread.
pub const LocalHost = struct {
    allocator: std.mem.Allocator,
    store: ?*kvstore.Store,
    tenant: []const u8,
    function_name: []const u8,
    /// Events this invocation publishes to functions continue its trace.
    invocation_id: []const u8 = "",
    trace_id: ?[]const u8 = null,
    grants: Grants,
    limits: Limits,
    resolver: ?FunctionResolver = null,
    secrets: ?SecretSource = null,
    key_sets: ?KeySetSource = null,
    stream_tokens: ?StreamTokenSource = null,
    stream_subscribers: ?StreamSubscriberSource = null,
    workflows: ?WorkflowSource = null,
    tx: ?kvstore.Transaction = null,
    published: usize = 0,

    /// Roll back a transaction left open (by a failed or killed invocation).
    pub fn finish(self: *LocalHost) void {
        if (self.tx) |*tx| if (tx.isActive()) tx.rollback() catch {};
        self.tx = null;
    }

    pub fn host(self: *LocalHost) Host {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = Host.VTable{
        .kv_get = kvGet,
        .kv_put = kvPut,
        .kv_delete = kvDelete,
        .kv_increment = kvIncrement,
        .kv_scan = kvScan,
        .publish = publish,
        .begin = begin,
        .commit = commit,
        .rollback = rollback,
        .doc_get = docGet,
        .doc_write = docWrite,
        .doc_query = docQuery,
        .doc_get_many = docGetMany,
        .secret_get = secretGet,
        .key_set = keySet,
        .stream_token = streamToken,
        .stream_subscribers = streamSubscribers,
        .workflow_start = workflowStart,
    };

    fn of(ptr: *anyopaque) *LocalHost {
        return @ptrCast(@alignCast(ptr));
    }

    fn requireStore(self: *LocalHost) Error!*kvstore.Store {
        return self.store orelse error.NoStore;
    }

    /// The active transaction, or null; a transaction that failed is an
    /// error until the script ends it.
    fn activeTx(self: *LocalHost) Error!?*kvstore.Transaction {
        const tx = if (self.tx) |*tx| tx else return null;
        if (!tx.isActive()) return error.TransactionFailed;
        return tx;
    }

    fn scopedKey(self: *LocalHost, key: []const u8) Error![]u8 {
        if (key.len > self.limits.max_key_bytes) return error.KeyTooLarge;
        const scoped = try self.allocator.alloc(u8, kv_prefix.len + key.len);
        @memcpy(scoped[0..kv_prefix.len], kv_prefix);
        @memcpy(scoped[kv_prefix.len..], key);
        return scoped;
    }

    fn kvGet(ptr: *anyopaque, allocator: std.mem.Allocator, key: []const u8) Error!?[]u8 {
        const self = of(ptr);
        if (!self.grants.kv_read) return error.KvReadDenied;
        const store = try self.requireStore();
        _ = try self.activeTx();
        const scoped = try self.scopedKey(key);
        defer self.allocator.free(scoped);
        return store.getRaw(allocator, scoped) catch |err| storageError(err);
    }

    fn kvPut(ptr: *anyopaque, key: []const u8, value: []const u8) Error!void {
        const self = of(ptr);
        if (!self.grants.kv_write) return error.KvWriteDenied;
        const store = try self.requireStore();
        if (value.len > self.limits.max_value_bytes + 1) return error.ValueTooLarge;
        const scoped = try self.scopedKey(key);
        defer self.allocator.free(scoped);
        if (try self.activeTx()) |tx| {
            tx.putRaw(scoped, value) catch |err| return storageError(err);
        } else store.putRaw(scoped, value) catch |err| return storageError(err);
    }

    fn kvDelete(ptr: *anyopaque, key: []const u8) Error!bool {
        const self = of(ptr);
        if (!self.grants.kv_write) return error.KvWriteDenied;
        const store = try self.requireStore();
        const scoped = try self.scopedKey(key);
        defer self.allocator.free(scoped);
        if (try self.activeTx()) |tx| return tx.deleteRaw(scoped) catch |err| storageError(err);
        return store.deleteRaw(scoped) catch |err| storageError(err);
    }

    fn kvIncrement(ptr: *anyopaque, key: []const u8, by: i64) Error!i64 {
        const self = of(ptr);
        if (!self.grants.kv_write) return error.KvWriteDenied;
        const store = try self.requireStore();
        const scoped = try self.scopedKey(key);
        defer self.allocator.free(scoped);
        var own_tx: ?kvstore.Transaction = null;
        const tx: *kvstore.Transaction = if (try self.activeTx()) |tx| tx else blk: {
            own_tx = store.beginTransaction() catch |err| return storageError(err);
            break :blk &own_tx.?;
        };
        errdefer if (own_tx) |*owned| owned.rollback() catch {};

        const current = store.getRaw(self.allocator, scoped) catch |err| return storageError(err);
        defer if (current) |bytes| self.allocator.free(bytes);
        var value: i64 = 0;
        if (current) |bytes| {
            if (bytes.len < 2 or bytes[0] != ValueTag.json) return error.NotAnInteger;
            value = std.fmt.parseInt(i64, bytes[1..], 10) catch return error.NotAnInteger;
        }
        const next = std.math.add(i64, value, by) catch return error.CounterOverflow;
        if (@abs(next) > max_safe_integer) return error.CounterOverflow;
        var buffer: [24]u8 = undefined;
        buffer[0] = ValueTag.json;
        const digits = std.fmt.bufPrint(buffer[1..], "{d}", .{next}) catch unreachable;
        tx.putRaw(scoped, buffer[0 .. digits.len + 1]) catch |err| return storageError(err);
        if (own_tx) |owned_value| {
            var owned = owned_value;
            own_tx = null;
            owned.commit() catch |err| return storageError(err);
        }
        return next;
    }

    fn kvScan(ptr: *anyopaque, allocator: std.mem.Allocator, prefix: []const u8, limit: usize) Error![]ScanEntry {
        const self = of(ptr);
        if (!self.grants.kv_read) return error.KvReadDenied;
        const store = try self.requireStore();
        _ = try self.activeTx();
        if (limit == 0 or limit > self.limits.max_scan_limit) return error.InvalidLimit;
        const scoped = try self.scopedKey(prefix);
        defer self.allocator.free(scoped);
        var page = store.scan(self.allocator, scoped, null, limit, unixMs()) catch |err| return storageError(err);
        defer page.deinit();
        const entries = try allocator.alloc(ScanEntry, page.entries.len);
        var filled: usize = 0;
        errdefer freeScan(allocator, entries[0..filled]);
        for (page.entries, entries) |entry, *out| {
            const out_key = try allocator.dupe(u8, entry.key[kv_prefix.len..]);
            errdefer allocator.free(out_key);
            out.* = .{ .key = out_key, .value = try allocator.dupe(u8, entry.value) };
            filled += 1;
        }
        return entries;
    }

    fn publish(ptr: *anyopaque, destination: []const u8, event_type: []const u8, payload: Payload) Error![32]u8 {
        const self = of(ptr);
        if (!manifest_mod.validDestination(destination)) return error.InvalidDestination;
        if (!self.grants.allowsPublish(destination)) return error.PublishDenied;
        if (event_type.len == 0 or event_type.len > 128 or std.mem.findScalar(u8, event_type, 0) != null) return error.InvalidEventType;
        const store = try self.requireStore();
        if (self.published >= self.limits.max_published_events) return error.TooManyEvents;

        const target = manifest_mod.functionTarget(destination);
        if (manifest_mod.streamTarget(destination) != null) {
            // Checked here so a bad event fails the call, not the relay.
            if (!manifest_mod.validStreamEventType(event_type)) return error.InvalidEventType;
            const text = payload.raw orelse payload.json;
            if (text.len > manifest_mod.max_stream_event_bytes) return error.PayloadTooLarge;
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidPayload;
        }
        var owned_payload: ?[]u8 = null;
        defer if (owned_payload) |bytes| self.allocator.free(bytes);
        const bytes = if (target) |name| blk: {
            const resolver = self.resolver orelse return error.FunctionDestinationsUnavailable;
            const version = resolver.resolve(resolver.context, self.tenant, name) orelse return error.UnknownFunction;
            owned_payload = envelope.encode(self.allocator, version, "event", payload.json, .{
                .trace_id = self.trace_id,
                .parent_id = if (self.invocation_id.len > 0) self.invocation_id else null,
            }) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidEnvelope => error.PayloadTooLarge,
            };
            break :blk owned_payload.?;
        } else payload.raw orelse payload.json;
        if (bytes.len > self.limits.max_payload_bytes) return error.PayloadTooLarge;

        const now = unixMs();
        const event_id = orderedEventId(now);
        const event: kvstore.OutboxEvent = .{
            .tenant_id = self.tenant,
            .event_id = &event_id,
            .destination = destination,
            .event_type = event_type,
            .aggregate_id = target orelse self.function_name,
            .payload = bytes,
            .available_at_ms = now,
            .created_at_ms = now,
        };
        if (try self.activeTx()) |tx| {
            tx.enqueue(event) catch |err| return storageError(err);
        } else {
            var tx = store.beginTransaction() catch |err| return storageError(err);
            tx.enqueue(event) catch |err| return storageError(err);
            tx.commit() catch |err| return storageError(err);
        }
        self.published += 1;
        return event_id;
    }

    fn begin(ptr: *anyopaque) Error!void {
        const self = of(ptr);
        const store = try self.requireStore();
        if (self.tx != null) return error.NestedTransaction;
        self.tx = store.beginTransaction() catch |err| return storageError(err);
    }

    fn commit(ptr: *anyopaque) Error!void {
        const self = of(ptr);
        var tx = self.tx orelse return error.NoTransaction;
        self.tx = null;
        if (!tx.isActive()) return error.TransactionFailed;
        tx.commit() catch |err| return storageError(err);
    }

    fn rollback(ptr: *anyopaque) void {
        of(ptr).finish();
    }

    fn checkDocuments(self: *LocalHost, collection: []const u8, write: bool) Error!*kvstore.Store {
        if (!documents.validCollection(collection, self.limits.documents)) return error.InvalidCollection;
        if (!self.grants.allowsDocuments(collection, write)) return if (write) error.DocumentWriteDenied else error.DocumentReadDenied;
        return self.requireStore();
    }

    fn docGet(ptr: *anyopaque, allocator: std.mem.Allocator, collection: []const u8, id: []const u8, include_json: []const u8) Error!?[]u8 {
        const self = of(ptr);
        const store = try self.checkDocuments(collection, false);
        _ = try self.activeTx();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (include_json.len == 0) {
            var document = (documents.get(store, self.allocator, collection, id, self.limits.documents) catch |err| return documentError(err)) orelse return null;
            defer document.deinit();
            try writeDocumentJson(&out, allocator, document);
            return try out.toOwnedSlice(allocator);
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const parsed = try parseInclude(arena.allocator(), include_json, self.limits.documents);
        const include = documents.linkedIncludes(store, arena.allocator(), collection, parsed) catch |err| return documentError(err);
        try self.checkIncludes(include);
        var resolved = (documents.getIncluding(store, self.allocator, collection, id, include, self.limits.documents) catch |err| return documentError(err)) orelse return null;
        defer resolved.deinit();
        try writeDocumentJson(&out, allocator, resolved.document);
        out.items.len -= 1; // the closing brace
        try out.appendSlice(allocator, ",\"included\":");
        try writeIncludedJson(&out, allocator, resolved.included);
        try out.append(allocator, '}');
        return try out.toOwnedSlice(allocator);
    }

    /// The read grant on every collection an include reads from, checked
    /// before anything is read.
    fn checkIncludes(self: *LocalHost, include: []const documents.Include) Error!void {
        for (include) |entry| _ = try self.checkDocuments(entry.from, false);
    }

    fn docWrite(ptr: *anyopaque, op: documents.WriteOp) Error!?documents.Write {
        const self = of(ptr);
        const collection = switch (op) {
            inline else => |value| value.collection,
        };
        const store = try self.checkDocuments(collection, true);
        if (try self.activeTx()) |tx| return documents.writeIn(tx, op, self.limits.documents) catch |err| documentError(err);
        return documents.write(store, op, self.limits.documents) catch |err| documentError(err);
    }

    fn secretGet(ptr: *anyopaque, allocator: std.mem.Allocator, name: []const u8) Error!?[]u8 {
        const self = of(ptr);
        if (!self.grants.allowsSecret(name)) return error.SecretDenied;
        const source = self.secrets orelse return error.SecretsUnavailable;
        return source.get(source.context, allocator, self.tenant, name);
    }

    fn keySet(ptr: *anyopaque, allocator: std.mem.Allocator, uri: []const u8, refresh: bool) Error![]u8 {
        const self = of(ptr);
        if (!self.grants.allowsKeySet(uri)) return error.KeySetDenied;
        const source = self.key_sets orelse return error.KeySetUnavailable;
        return source.fetch(source.context, allocator, uri, refresh);
    }

    fn streamToken(ptr: *anyopaque, allocator: std.mem.Allocator, channels: []const u8, ttl_ms: i64, send: bool) Error![]u8 {
        const self = of(ptr);
        if (ttl_ms < min_stream_token_ttl_ms or ttl_ms > max_stream_token_ttl_ms) return error.InvalidStreamToken;
        var names: [max_stream_token_channels][]const u8 = undefined;
        var count: usize = 0;
        var parts = std.mem.splitScalar(u8, channels, ',');
        while (parts.next()) |channel| {
            if (count == names.len) return error.InvalidStreamToken;
            // Not `*`: functions hold grants for named channels only.
            if (!manifest_mod.validStreamChannel(channel)) return error.InvalidStreamToken;
            var grant_buffer: [8 + 64]u8 = undefined;
            const destination = std.fmt.bufPrint(&grant_buffer, "stream:{s}", .{channel}) catch return error.InvalidStreamToken;
            if (!self.grants.allowsPublish(destination)) return error.PublishDenied;
            names[count] = channel;
            count += 1;
        }
        const source = self.stream_tokens orelse return error.StreamTokensUnavailable;
        return source.issue(source.context, allocator, self.tenant, names[0..count], ttl_ms, send);
    }

    fn streamSubscribers(ptr: *anyopaque, allocator: std.mem.Allocator, pattern: []const u8) Error![]u8 {
        const self = of(ptr);
        if (!manifest_mod.validStreamPattern(pattern)) return error.InvalidStreamPattern;
        var grant_buffer: [8 + 65]u8 = undefined;
        const destination = std.fmt.bufPrint(&grant_buffer, "stream:{s}", .{pattern}) catch return error.InvalidStreamPattern;
        if (!self.grants.allowsPublish(destination)) return error.PublishDenied;
        const source = self.stream_subscribers orelse return error.StreamSubscribersUnavailable;
        return source.list(source.context, allocator, self.tenant, pattern);
    }

    fn workflowStart(ptr: *anyopaque, name: []const u8, run_id: []const u8, input_json: []const u8) Error!void {
        const self = of(ptr);
        if (!manifest_mod.validName(name) or !self.grants.allowsWorkflow(name)) return error.WorkflowDenied;
        if (!validRunId(run_id)) return error.InvalidRunId;
        if (input_json.len > max_workflow_input_bytes) return error.PayloadTooLarge;
        const store = try self.requireStore();
        const source = self.workflows orelse return error.WorkflowsUnavailable;
        if (!try source.exists(source.context, self.tenant, name)) return error.WorkflowNotFound;
        if (self.published >= self.limits.max_published_events) return error.TooManyEvents;

        var destination_buffer: [manifest_mod.workflow_destination_prefix.len + manifest_mod.max_name_bytes]u8 = undefined;
        const destination = std.fmt.bufPrint(&destination_buffer, "{s}{s}", .{ manifest_mod.workflow_destination_prefix, name }) catch unreachable;
        var payload: std.Io.Writer.Allocating = .init(self.allocator);
        defer payload.deinit();
        const w = &payload.writer;
        w.writeAll("{\"start\":{\"runId\":") catch return error.OutOfMemory;
        std.json.Stringify.value(run_id, .{}, w) catch return error.OutOfMemory;
        w.writeAll(",\"input\":") catch return error.OutOfMemory;
        w.writeAll(input_json) catch return error.OutOfMemory;
        if (self.trace_id) |trace_id| {
            w.writeAll(",\"traceId\":") catch return error.OutOfMemory;
            std.json.Stringify.value(trace_id, .{}, w) catch return error.OutOfMemory;
        }
        w.writeAll("}}") catch return error.OutOfMemory;

        const now = unixMs();
        const event_id = orderedEventId(now);
        const event: kvstore.OutboxEvent = .{
            .tenant_id = self.tenant,
            .event_id = &event_id,
            .destination = destination,
            .event_type = workflow_start_event_type,
            .aggregate_id = run_id,
            .payload = payload.written(),
            .available_at_ms = now,
            .created_at_ms = now,
        };
        if (try self.activeTx()) |tx| {
            tx.enqueue(event) catch |err| return storageError(err);
        } else {
            var tx = store.beginTransaction() catch |err| return storageError(err);
            tx.enqueue(event) catch |err| return storageError(err);
            tx.commit() catch |err| return storageError(err);
        }
        self.published += 1;
    }

    fn docQuery(ptr: *anyopaque, allocator: std.mem.Allocator, collection: []const u8, spec_json: []const u8) Error![]u8 {
        const self = of(ptr);
        const store = try self.checkDocuments(collection, false);
        _ = try self.activeTx();
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var spec = documents.parseQuery(arena.allocator(), spec_json, self.limits.documents) catch |err| return documentError(err);
        spec.include = documents.linkedIncludes(store, arena.allocator(), collection, spec.include) catch |err| return documentError(err);
        try self.checkIncludes(spec.include);
        var page = documents.query(store, self.allocator, collection, spec, self.limits.documents) catch |err| return documentError(err);
        defer page.deinit();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try writeQueryPageJson(&out, allocator, page, spec.include.len > 0);
        return out.toOwnedSlice(allocator);
    }

    fn docGetMany(ptr: *anyopaque, allocator: std.mem.Allocator, collection: []const u8, ids_json: []const u8) Error![]u8 {
        const self = of(ptr);
        const store = try self.checkDocuments(collection, false);
        _ = try self.activeTx();
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const ids = try parseIds(arena.allocator(), ids_json, self.limits.documents);
        const found = documents.getMany(store, self.allocator, collection, ids, self.limits.documents) catch |err| return documentError(err);
        defer documents.freeMany(self.allocator, found);
        return writeDocumentsJson(allocator, found);
    }
};

/// The ids of a JSON array of strings, for `docGetMany`. Anything else is
/// `error.InvalidDocumentId`; more than the batch limit is
/// `error.TooManyIds`.
pub fn parseIds(arena: std.mem.Allocator, ids_json: []const u8, limits: documents.Limits) Error![]const []const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, ids_json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidDocumentId,
    };
    return idsOf(arena, parsed, limits);
}

/// The ids of a parsed JSON array of strings; see `parseIds`.
pub fn idsOf(arena: std.mem.Allocator, parsed: std.json.Value, limits: documents.Limits) Error![]const []const u8 {
    const items = switch (parsed) {
        .array => |array| array.items,
        else => return error.InvalidDocumentId,
    };
    if (items.len > limits.max_batch_ids) return error.TooManyIds;
    const ids = try arena.alloc([]const u8, items.len);
    for (items, ids) |item, *id| id.* = switch (item) {
        .string => |text| text,
        else => return error.InvalidDocumentId,
    };
    return ids;
}

/// A JSON include list (`[{"field", "from"}, ...]`), for `docGet`.
pub fn parseInclude(arena: std.mem.Allocator, include_json: []const u8, limits: documents.Limits) Error![]const documents.Include {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, include_json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidQuery,
    };
    return documents.parseIncludeValue(arena, parsed, limits) catch |err| documentError(err);
}

/// `{"docs":[...],"cursor":...}`, and `"included"` when `with_included`.
pub fn writeQueryPageJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, page: documents.QueryPage, with_included: bool) error{OutOfMemory}!void {
    try out.appendSlice(allocator, "{\"docs\":[");
    for (page.documents, 0..) |document, index| {
        if (index != 0) try out.append(allocator, ',');
        try writeDocumentJson(out, allocator, document);
    }
    try out.appendSlice(allocator, "],\"cursor\":");
    if (page.cursor) |cursor| try appendJsonString(out, allocator, cursor) else try out.appendSlice(allocator, "null");
    if (with_included) {
        try out.appendSlice(allocator, ",\"included\":");
        try writeIncludedJson(out, allocator, page.included);
    }
    try out.append(allocator, '}');
}

/// `{collection: {id: document}}`.
pub fn writeIncludedJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, included: []const documents.Included) error{OutOfMemory}!void {
    try out.append(allocator, '{');
    for (included, 0..) |group, group_index| {
        if (group_index != 0) try out.append(allocator, ',');
        try appendJsonString(out, allocator, group.collection);
        try out.appendSlice(allocator, ":{");
        for (group.documents, 0..) |document, index| {
            if (index != 0) try out.append(allocator, ',');
            try appendJsonString(out, allocator, document.id);
            try out.append(allocator, ':');
            try writeDocumentJson(out, allocator, document);
        }
        try out.append(allocator, '}');
    }
    try out.append(allocator, '}');
}

/// `[document | null, ...]` as JSON.
pub fn writeDocumentsJson(allocator: std.mem.Allocator, found: []const ?documents.Document) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '[');
    for (found, 0..) |slot, index| {
        if (index != 0) try out.append(allocator, ',');
        if (slot) |document| try writeDocumentJson(&out, allocator, document) else try out.appendSlice(allocator, "null");
    }
    try out.append(allocator, ']');
    return out.toOwnedSlice(allocator);
}

const max_safe_integer: u64 = 9007199254740991;

/// A document as `{"id","data","version","createdAtMs","updatedAtMs"}`.
pub fn writeDocumentJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, document: documents.Document) error{OutOfMemory}!void {
    try out.appendSlice(allocator, "{\"id\":");
    try appendJsonString(out, allocator, document.id);
    try out.print(allocator, ",\"data\":{s},\"version\":{d},\"createdAtMs\":{d},\"updatedAtMs\":{d}}}", .{ document.data, document.version, document.created_at_ms, document.updated_at_ms });
}

/// Append `text` (valid UTF-8) as a JSON string.
pub fn appendJsonString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}!void {
    try out.append(allocator, '"');
    for (text) |byte| switch (byte) {
        '"' => try out.appendSlice(allocator, "\\\""),
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        '\r' => try out.appendSlice(allocator, "\\r"),
        '\t' => try out.appendSlice(allocator, "\\t"),
        0...8, 11, 12, 14...0x1f => try out.print(allocator, "\\u{x:0>4}", .{byte}),
        else => try out.append(allocator, byte),
    };
    try out.append(allocator, '"');
}

fn storageError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Busy => error.Busy,
        error.TransactionClosed => error.TransactionFailed,
        error.TransactionActive => error.NestedTransaction,
        else => error.Storage,
    };
}

fn documentError(err: documents.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound => error.NotFound,
        error.DuplicateKey => error.AlreadyExists,
        error.Conflict => error.Conflict,
        error.InvalidCollection => error.InvalidCollection,
        error.InvalidDocumentId => error.InvalidDocumentId,
        error.InvalidDocument => error.InvalidDocument,
        error.DocumentTooLarge => error.DocumentTooLarge,
        error.InvalidQuery => error.InvalidQuery,
        error.InvalidField => error.InvalidField,
        error.InvalidCursor => error.InvalidCursor,
        error.InvalidLimit => error.InvalidLimit,
        error.QueryTooExpensive => error.QueryTooExpensive,
        error.IndexRequired => error.IndexRequired,
        error.TooManyIds => error.TooManyIds,
        error.Referenced => error.Referenced,
        error.UnknownLink => error.UnknownLink,
        error.LinkActionsUnavailable => error.LinkActionsUnavailable,
        else => storageError(err),
    };
}

var event_counter = std.atomic.Value(u32).init(0);

/// 32 hex characters that sort by publish order: the relay delivers events
/// created in the same millisecond in event-id order, so several points
/// published to one stream channel at once arrive in the order published.
/// Milliseconds (12), a process-wide counter (8), then randomness (12).
fn orderedEventId(now_ms: i64) [32]u8 {
    var random: [6]u8 = undefined;
    os.randomBytes(&random);
    var id: [32]u8 = undefined;
    const counter = event_counter.fetchAdd(1, .monotonic);
    _ = std.fmt.bufPrint(&id, "{x:0>12}{x:0>8}{s}", .{ @as(u48, @truncate(@as(u64, @bitCast(now_ms)))), counter, std.fmt.bytesToHex(random, .lower) }) catch unreachable;
    return id;
}

test "event ids sort by publish order" {
    const first = orderedEventId(1000);
    const second = orderedEventId(1000);
    const later = orderedEventId(1001);
    try std.testing.expect(std.mem.lessThan(u8, &first, &second) and std.mem.lessThan(u8, &second, &later));
    for (first) |byte| try std.testing.expect(std.ascii.isHex(byte));
}
