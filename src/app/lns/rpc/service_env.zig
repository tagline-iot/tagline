//! Dependencies shared by the management handlers.
//!
//! The random source and wall clock are injected so callers can supply fixed
//! values in tests. PBKDF2 work uses the configured derivation runner and
//! returns to the loop through a caller-owned verifier job.
//! OCaml `lib/lns_rpc/service_env.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const store = @import("../store.zig");
const domain = @import("../domain.zig");
const StoreCallModule = @import("store_call.zig");
const StoreCall = StoreCallModule.StoreCall;
const Derivation = @import("derivation.zig");
const SecretHash = @import("secret_hash.zig");
const observability = @import("../../../lib/observability.zig");

pub const WallClock = struct {
    context: *anyopaque,
    now_ms: *const fn (*anyopaque) i64,

    pub fn now(self: WallClock) i64 {
        return self.now_ms(self.context);
    }
};

pub const ServiceEnv = struct {
    store: StoreCall,
    clock: WallClock,
    random: StoreCallModule.Random,
    derivation: Derivation.Derivation,
    iterations: u32,
    observer: observability.Observer,

    pub fn init(
        service: *store.Service.Service,
        clock: WallClock,
        random: StoreCallModule.Random,
        derivation: Derivation.Derivation,
        iterations: u32,
        retry_after_ms: i64,
        observer: observability.Observer,
    ) error{InvalidArgument}!ServiceEnv {
        if (iterations == 0 or iterations > SecretHash.max_iterations) return error.InvalidArgument;
        return .{
            .store = StoreCall.init(service, retry_after_ms, observer),
            .clock = clock,
            .random = random,
            .derivation = derivation,
            .iterations = iterations,
            .observer = observer,
        };
    }

    /// Generates the server's 16-character lowercase hexadecimal resource ID.
    pub fn generateId(self: *const ServiceEnv) domain.ResourceId {
        var raw: [8]u8 = undefined;
        self.random.fill(self.random.context, &raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        return domain.ResourceId.ofString(&hex) catch unreachable;
    }

    /// The PBKDF2 verifier computation. Embed this value in the owner that
    /// also owns `secret` and retain both until `done` runs. The `secret` is
    /// borrowed only for the job's lifetime and is never logged.
    pub fn VerifierJob(comptime Context: type) type {
        return struct {
            const Self = @This();

            job: Derivation.Job = .{ .work = work, .complete = complete },
            env: *const ServiceEnv,
            arena: Allocator,
            scheme: SecretHash.Scheme,
            secret: []const u8,
            context: Context,
            done: *const fn (Context, anyerror![]const u8) void,
            salt: [SecretHash.salt_bytes]u8 = undefined,
            digest: [SecretHash.digest_bytes]u8 = undefined,
            derive_error: ?anyerror = null,

            /// Fills the salt, then submits PBKDF2. With the inline runner the
            /// completion may run before this method returns.
            pub fn start(
                self: *Self,
                env: *const ServiceEnv,
                arena: Allocator,
                scheme: SecretHash.Scheme,
                secret: []const u8,
                context: Context,
                done: *const fn (Context, anyerror![]const u8) void,
            ) void {
                self.* = .{
                    .env = env,
                    .arena = arena,
                    .scheme = scheme,
                    .secret = secret,
                    .context = context,
                    .done = done,
                };
                env.random.fill(env.random.context, &self.salt);
                env.derivation.run(&self.job);
            }

            fn work(job: *Derivation.Job) void {
                const self: *Self = @fieldParentPtr("job", job);
                self.digest = SecretHash.derive(self.env.iterations, &self.salt, self.secret) catch |err| {
                    self.derive_error = err;
                    return;
                };
            }

            fn complete(job: *Derivation.Job) void {
                const self: *Self = @fieldParentPtr("job", job);
                if (self.derive_error) |err| {
                    self.done(self.context, err);
                    return;
                }
                const verifier = SecretHash.Verifier.make(
                    self.scheme,
                    self.env.iterations,
                    &self.salt,
                    &self.digest,
                ) catch |err| {
                    self.done(self.context, err);
                    return;
                };
                self.done(self.context, verifier.encode(self.arena));
            }
        };
    }
};

// PORT STATUS
// source: lib/lns_rpc/service_env.ml (+ .mli)
// todos: 0    confidence: medium
// note: `random : int -> string` becomes a fill callback; `new_verifier`
//       becomes `VerifierJob` because PBKDF2 must not block the libuv loop
