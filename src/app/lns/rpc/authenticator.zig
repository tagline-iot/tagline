//! API-key verification over the LNS storage worker, with bounded caching and
//! off-loop PBKDF2. Failures reveal no distinction between unusable keys.
//! OCaml `lib/lns_rpc/authenticator.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const store = @import("../store.zig");
const domain = @import("../domain.zig");
const ApiError = @import("api_error.zig").ApiError;
const ApiKeyModule = @import("api_key.zig");
const ApiKey = ApiKeyModule.ApiKey;
const AuthLimit = @import("auth_limit.zig");
const DerivationModule = @import("derivation.zig");
const Derivation = DerivationModule.Derivation;
const KeyCacheModule = @import("key_cache.zig");
const KeyCache = KeyCacheModule.KeyCache;
const Principal = @import("principal.zig").Principal;
const Scope = @import("scope.zig").Scope;
const SecretHash = @import("secret_hash.zig");
const StoreCall = @import("store_call.zig").StoreCall;
const StringListJson = @import("string_list_json.zig");
const Timestamp = @import("timestamp.zig");
const Rows = store.Rows;
const Result = @import("../../../lib/result.zig").Result;
const observability = @import("../../../lib/observability.zig");

pub const Time = struct {
    context: *anyopaque,
    monotonic_ns: *const fn (*anyopaque) u64,
    wall_ms: *const fn (*anyopaque) i64,

    pub fn monotonicNow(self: Time) u64 {
        return self.monotonic_ns(self.context);
    }

    pub fn wallNow(self: Time) i64 {
        return self.wall_ms(self.context);
    }
};

pub const Authenticator = struct {
    allocator: Allocator,
    calls: StoreCall,
    derivation: Derivation,
    time: Time,
    cache: KeyCache,
    retry_after_ms: i64,

    pub fn init(
        allocator: Allocator,
        service: *store.Service.Service,
        derivation: Derivation,
        time: Time,
        cache_capacity: usize,
        cache_ttl_seconds: f64,
        retry_after_ms: i64,
    ) (Allocator.Error || error{InvalidArgument})!Authenticator {
        if (retry_after_ms < 0) return error.InvalidArgument;
        return .{
            .allocator = allocator,
            .calls = StoreCall.init(service, retry_after_ms, observability.noop),
            .derivation = derivation,
            .time = time,
            .cache = try KeyCache.init(allocator, cache_capacity, cache_ttl_seconds),
            .retry_after_ms = retry_after_ms,
        };
    }

    pub fn deinit(self: *Authenticator) void {
        self.cache.deinit();
    }

    /// Begin verification. `self` must remain alive until `done`; the supplied
    /// operation must also remain alive until its callback completes.
    pub fn Operation(comptime Context: type) type {
        return struct {
            const Self = @This();
            const LookupResult = Result(?Rows.ApiKeys, ApiError);
            const StoreOperation = StoreCall.Operation(*Self, LookupResult, store.Management.Error);

            operation: StoreOperation = undefined,
            derivation_job: DerivationModule.Job = .{ .work = work, .complete = complete },
            auth: *Authenticator,
            arena: Allocator,
            context: Context,
            done: *const fn (Context, Result(Principal, ApiError)) void,
            token: []const u8,
            fingerprint: [32]u8,
            parsed: ?ApiKey = null,
            verifier: ?SecretHash.Verifier = null,
            principal: ?Principal = null,
            limiter: ?*AuthLimit.Limiter = null,
            expiry_ms: ?i64 = null,
            generation_snapshot: u64 = 0,
            derived: [SecretHash.digest_bytes]u8 = undefined,
            derive_failed: bool = false,

            pub fn start(
                self: *Self,
                auth: *Authenticator,
                arena: Allocator,
                token: []const u8,
                limiter: ?*AuthLimit.Limiter,
                context: Context,
                done: *const fn (Context, Result(Principal, ApiError)) void,
            ) void {
                self.* = .{
                    .auth = auth,
                    .arena = arena,
                    .context = context,
                    .done = done,
                    .token = token,
                    .fingerprint = ApiKeyModule.fingerprint(token),
                    .limiter = limiter,
                    .generation_snapshot = auth.cache.generation(),
                };
                const now_ns = auth.time.monotonicNow();
                if (limiter) |l| if (l.admit(now_ns)) |retry| {
                    self.finish(.{ .err = .{ .overloaded = .{ .retry_after_ms = retry } } });
                    return;
                };
                if (auth.cache.find(self.fingerprint, now_ns, auth.time.wallNow())) |entry| {
                    self.finish(.{ .ok = entry.principal });
                    return;
                }
                self.parsed = ApiKeyModule.parse(token);
                if (self.parsed == null) return self.reject();
                self.operation = .{
                    .context = self,
                    .operation = readKey,
                    .map_job_error = mapStoreError,
                    .done = storeDone,
                };
                if (self.operation.start(&auth.calls, .read, .empty)) |err| {
                    self.finish(.{ .err = err });
                    return;
                }
            }

            fn readKey(self: *Self, db: *store.T) anyerror!Result(LookupResult, store.Management.Error) {
                const key = self.parsed.?;
                var rows = db.query("SELECT tenant_id FROM api_keys WHERE id = ?", &.{store.T.text(key.id.toString())}) catch
                    return .{ .ok = .{ .err = .{ .unavailable = .storage_unavailable } } };
                defer rows.deinit();
                if (!(try rows.next())) return .{ .ok = .{ .ok = null } };
                const tenant_text = rows.columnText(0);
                const tenant = domain.TenantId.ofString(tenant_text) catch return .{ .ok = .{ .ok = null } };
                return switch (store.Management.ApiKeys.lookupKey(db, self.arena, tenant, key.id)) {
                    .ok => |row| .{ .ok = .{ .ok = row } },
                    .err => |err| switch (err) {
                        .not_found => .{ .ok = .{ .ok = null } },
                        else => .{ .ok = .{ .err = .{ .unavailable = .storage_unavailable } } },
                    },
                };
            }

            fn mapStoreError(err: store.Management.Error) ApiError {
                _ = err;
                return .{ .unavailable = .storage_unavailable };
            }

            fn storeDone(context: *Self, outcome: anyerror!Result(LookupResult, ApiError)) void {
                const result = outcome catch {
                    context.finish(.{ .err = .{ .unavailable = .storage_unavailable } });
                    return;
                };
                switch (result) {
                    .err => |err| context.finish(.{ .err = err }),
                    .ok => |lookup| switch (lookup) {
                        .err => |err| context.finish(.{ .err = err }),
                        .ok => |maybe_row| {
                            const row = maybe_row orelse return context.reject();
                            context.prepare(row) catch return context.reject();
                            context.auth.derivation.run(&context.derivation_job);
                        },
                    },
                }
            }

            fn prepare(self: *Self, row: Rows.ApiKeys) anyerror!void {
                if (row.revoked_at != null) return error.InvalidVerifier;
                const expires = if (row.expires_at) |text| Timestamp.ofSql(text) orelse return error.InvalidVerifier else null;
                if (expires) |at| if (self.auth.time.wallNow() >= at) return error.InvalidVerifier;
                const verifier = SecretHash.parse(.api_key, row.secret_hash) orelse return error.InvalidVerifier;
                const spellings = (try StringListJson.decode(self.arena, row.scopes_json)) orelse return error.InvalidVerifier;
                const scopes = try self.arena.alloc(Scope, spellings.len);
                for (spellings, scopes) |spelling, *scope| scope.* = Scope.ofString(spelling) orelse return error.InvalidVerifier;
                self.verifier = verifier;
                self.principal = .{ .key_id = row.id, .tenant = row.tenant_id, .scopes = scopes };
                self.derived = undefined;
                self.expiry_ms = expires;
            }

            fn work(job: *DerivationModule.Job) void {
                const self: *Self = @fieldParentPtr("derivation_job", job);
                const verifier = self.verifier.?;
                self.derived = SecretHash.derive(verifier.iterations, &verifier.salt, self.token) catch {
                    self.derive_failed = true;
                    return;
                };
            }

            fn complete(job: *DerivationModule.Job) void {
                const self: *Self = @fieldParentPtr("derivation_job", job);
                if (self.derive_failed or !self.verifier.?.matches(&self.derived)) return self.reject();
                const entry = KeyCacheModule.Entry{ .principal = self.principal.?, .expires_at_ms = self.expiry_ms };
                const now_ns = self.auth.time.monotonicNow();
                self.auth.cache.add(self.fingerprint, entry, now_ns, self.auth.time.wallNow(), self.generation_snapshot) catch {
                    // Cache allocation must not fail authentication.
                };
                self.finish(.{ .ok = entry.principal });
            }

            fn reject(self: *Self) void {
                if (self.limiter) |limiter| limiter.recordFailure(self.auth.time.monotonicNow());
                self.finish(.{ .err = .{ .unauthenticated = .invalid_key } });
            }

            fn finish(self: *Self, result: Result(Principal, ApiError)) void {
                self.done(self.context, result);
            }
        };
    }

    pub fn evict(self: *Authenticator, id: domain.ResourceId) void {
        self.cache.evictKey(id);
    }

    pub fn cached(self: *const Authenticator) usize {
        return self.cache.len();
    }
};

// PORT STATUS
// source: lib/lns_rpc/authenticator.ml (+ .mli)
// todos: 0    confidence: medium
// note: storage and PBKDF2 complete through owned callbacks; time and limiter are explicit
