//! Port of tools/thrift_gen/thrift_gen.ml: the IDL code generator and
//! compatibility checker.
//!
//!     thrift_gen zig --out DIR FILE.thrift ...
//!     thrift_gen compat OLD_DIR NEW_DIR
//!
//! `zig` writes one `<stem>.zig` per input (see emitter.zig); pass included
//! IDL files as inputs too when their modules are needed. `compat` pairs
//! the `.thrift` files of two snapshots by relative path and prints located
//! breaking changes, failing when there are any.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const idl = @import("../../lib/thrift/idl.zig");
const Ast = idl.Ast;
const emitter = @import("emitter.zig");

pub const source_limit = 1024 * 1024;

const Failure = error{Reported};

/// Parses every reachable file once and resolves includes by the including
/// file and the include text (`load_sources`).
const Loader = struct {
    arena: Allocator,
    io: Io,
    message: []const u8 = "",
    documents: std.StringHashMapUnmanaged(*const Ast.Document) = .empty,
    includes: std.StringHashMapUnmanaged(*const Ast.Document) = .empty,

    fn fail(l: *Loader, comptime fmt: []const u8, args: anytype) Failure {
        l.message = std.fmt.allocPrint(l.arena, fmt, args) catch "out of memory";
        return error.Reported;
    }

    fn load(l: *Loader, path: []const u8) (Failure || Allocator.Error)!*const Ast.Document {
        const file = Io.Dir.cwd().realPathFileAlloc(l.io, path, l.arena) catch |e| return l.fail("realpath {s}: {t}", .{ path, e });
        if (l.documents.get(file)) |d| return d;
        const source = Io.Dir.cwd().readFileAlloc(l.io, file, l.arena, .limited(source_limit + 1)) catch |e| return l.fail("open {s}: {t}", .{ file, e });
        const doc = try l.arena.create(Ast.Document);
        doc.* = switch (try idl.Parser.parse(l.arena, idl.Parser.default_limits, file, source)) {
            .ok => |d| d,
            .err => |d| return l.fail("{f}", .{d}),
        };
        try l.documents.put(l.arena, file, doc);
        for (doc.includes) |inc| {
            const target = try std.fs.path.join(l.arena, &.{ std.fs.path.dirname(file) orelse ".", inc.value });
            const included = l.load(target) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                // Located at the include, as OCaml's Semantic diagnostic.
                error.Reported => if (std.mem.startsWith(u8, l.message, "realpath ") or std.mem.startsWith(u8, l.message, "open "))
                    return l.fail("{s}:{d}:{d}: {s}", .{ inc.at.file, inc.at.line, inc.at.column, l.message })
                else
                    return error.Reported,
            };
            try l.includes.put(l.arena, try key(l.arena, file, inc.value), included);
        }
        return doc;
    }

    fn key(arena: Allocator, from: []const u8, path: []const u8) Allocator.Error![]const u8 {
        return std.mem.concat(arena, u8, &.{ from, "\x00", path });
    }

    fn resolveFn(ctx: *const anyopaque, from: []const u8, path: []const u8) ?*const Ast.Document {
        const l: *const Loader = @ptrCast(@alignCast(ctx));
        var buf: [4096]u8 = undefined;
        if (from.len + 1 + path.len > buf.len) return null;
        @memcpy(buf[0..from.len], from);
        buf[from.len] = 0;
        @memcpy(buf[from.len + 1 ..][0..path.len], path);
        return l.includes.get(buf[0 .. from.len + 1 + path.len]);
    }

    fn resolver(l: *const Loader) idl.Validate.Resolver {
        return .{ .ctx = l, .resolveFn = resolveFn };
    }

    /// Loads `paths` and validates each root.
    fn roots(l: *Loader, paths: []const []const u8) (Failure || Allocator.Error)![]const *const Ast.Document {
        const docs = try l.arena.alloc(*const Ast.Document, paths.len);
        for (paths, docs) |p, *d| d.* = try l.load(p);
        for (docs) |d| switch (try idl.Validate.check(l.arena, l.resolver(), d)) {
            .ok => {},
            .err => |diag| return l.fail("{f}", .{diag}),
        };
        return docs;
    }
};

fn generate(arena: Allocator, io: Io, l: *Loader, out: []const u8, paths: []const []const u8) (Failure || Allocator.Error)!void {
    const docs = try l.roots(paths);
    var outputs: std.StringArrayHashMapUnmanaged(struct { path: []const u8, doc: *const Ast.Document }) = .empty;
    for (paths, docs) |p, d| {
        const s = try emitter.stem(arena, p);
        if (outputs.get(s)) |previous| return l.fail("{s} and {s} both generate {s}.zig", .{ previous.path, p, s });
        try outputs.put(arena, s, .{ .path = p, .doc = d });
    }
    Io.Dir.cwd().createDirPath(io, out) catch |e| return l.fail("mkdir {s}: {t}", .{ out, e });
    var it = outputs.iterator();
    while (it.next()) |entry| {
        const source = emitter.emit(arena, l.resolver(), entry.value_ptr.doc) catch |e| switch (e) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        };
        const target = try std.fmt.allocPrint(arena, "{s}/{s}.zig", .{ out, entry.key_ptr.* });
        Io.Dir.cwd().writeFile(io, .{ .sub_path = target, .data = source }) catch |e| return l.fail("write {s}: {t}", .{ target, e });
    }
}

/// `load_directory`: regular `.thrift` files below `root`, depth first in
/// name order, keyed by relative path.
fn loadDirectory(arena: Allocator, io: Io, l: *Loader, root: []const u8) (Failure || Allocator.Error)!idl.Compat.Schema {
    const real = Io.Dir.cwd().realPathFileAlloc(io, root, arena) catch |e| return l.fail("realpath {s}: {t}", .{ root, e });
    var relatives: std.ArrayList([]const u8) = .empty;
    try collect(arena, io, l, real, "", &relatives);
    const paths = try arena.alloc([]const u8, relatives.items.len);
    for (relatives.items, paths) |r, *p| p.* = try std.fs.path.join(arena, &.{ real, r });
    const docs = try l.roots(paths);
    const entries = try arena.alloc(idl.Compat.Entry, docs.len);
    for (relatives.items, docs, entries) |r, d, *e| e.* = .{ .key = r, .document = d };
    return .{ .documents = entries, .resolve = l.resolver() };
}

fn nameLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn collect(arena: Allocator, io: Io, l: *Loader, root: []const u8, relative: []const u8, out: *std.ArrayList([]const u8)) (Failure || Allocator.Error)!void {
    const path = if (relative.len == 0) root else try std.fs.path.join(arena, &.{ root, relative });
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e| return l.fail("opendir {s}: {t}", .{ path, e });
    defer dir.close(io);
    const Item = struct { name: []const u8, kind: Io.File.Kind };
    var items: std.ArrayList(Item) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |e| return l.fail("readdir {s}: {t}", .{ path, e })) |entry|
        try items.append(arena, .{ .name = try arena.dupe(u8, entry.name), .kind = entry.kind });
    std.mem.sort(Item, items.items, {}, struct {
        fn less(_: void, a: Item, b: Item) bool {
            return nameLess({}, a.name, b.name);
        }
    }.less);
    for (items.items) |item| {
        const rel = if (relative.len == 0) item.name else try std.fs.path.join(arena, &.{ relative, item.name });
        switch (item.kind) {
            .directory => try collect(arena, io, l, root, rel, out),
            .file => if (std.mem.endsWith(u8, item.name, ".thrift")) try out.append(arena, rel),
            else => {},
        }
    }
}

const usage =
    \\Usage: thrift_gen zig --out DIR FILE.thrift ...
    \\       thrift_gen compat OLD_DIR NEW_DIR
;

/// Runs one command; on failure the message for stderr is in `message`.
pub fn run(arena: Allocator, io: Io, args: []const []const u8, stdout: *Io.Writer, message: *[]const u8) (Allocator.Error || Io.Writer.Error)!bool {
    var l: Loader = .{ .arena = arena, .io = io };
    const ok = blk: {
        if (args.len == 2 and std.mem.eql(u8, args[1], "--help") or
            args.len == 3 and std.mem.eql(u8, args[2], "--help") and (std.mem.eql(u8, args[1], "zig") or std.mem.eql(u8, args[1], "compat")))
        {
            try stdout.print("{s}\n", .{usage});
            break :blk true;
        }
        if (args.len >= 5 and std.mem.eql(u8, args[1], "zig") and std.mem.eql(u8, args[2], "--out")) {
            generate(arena, io, &l, args[3], args[4..]) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Reported => break :blk false,
            };
            break :blk true;
        }
        if (args.len == 4 and std.mem.eql(u8, args[1], "compat")) {
            var old_loader: Loader = .{ .arena = arena, .io = io };
            const old = loadDirectory(arena, io, &old_loader, args[2]) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Reported => {
                    l.message = old_loader.message;
                    break :blk false;
                },
            };
            const new = loadDirectory(arena, io, &l, args[3]) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Reported => break :blk false,
            };
            const changes = try idl.Compat.check(arena, old, new);
            if (changes.len == 0) break :blk true;
            var text: Io.Writer.Allocating = .init(arena);
            for (changes, 0..) |c, i| {
                if (i > 0) text.writer.writeByte('\n') catch return error.OutOfMemory;
                text.writer.print("{f}", .{c}) catch return error.OutOfMemory;
            }
            l.message = text.written();
            break :blk false;
        }
        l.message = usage;
        break :blk false;
    };
    message.* = l.message;
    return ok;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var out_buf: [512]u8 = undefined;
    var stdout = Io.File.stdout().writer(init.io, &out_buf);
    var message: []const u8 = "";
    const plain = try arena.alloc([]const u8, args.len);
    for (args, plain) |a, *p| p.* = a;
    const ok = try run(arena, init.io, plain, &stdout.interface, &message);
    // A build tool whose output cannot be written fails, so the build
    // notices: main returning an error exits with status 1.
    try stdout.interface.flush();
    if (ok) return 0;
    var err_buf: [512]u8 = undefined;
    var stderr = Io.File.stderr().writer(init.io, &err_buf);
    try stderr.interface.print("{s}\n", .{message});
    try stderr.interface.flush();
    return 1;
}

// PORT STATUS
// source: tools/thrift_gen/thrift_gen.ml
// status: complete
// deviations: the `ocaml` command is `zig` (D7); output files are
//   `<stem>.zig`; IO goes through std.Io with failures reported as
//   "<operation> <path>: <error name>".

// Port of test/thrift_gen/thrift_gen_test.ml against the generated Zig
// fixture (sample.thrift + common.thrift, generated at build time), plus an
// in-process dispatcher/client exchange of the generated service.
const testing = std.testing;
const wire = @import("../../lib/thrift/wire.zig");
const F = @import("test/fixture_values.zig");
const common = F.common;
const sample = F.sample;
const Buffer = wire.Buffer;
const gpa = testing.allocator;
const Example = sample.Example;

fn reader(lim: wire.Limits, bytes: []const u8) wire.Reader {
    return wire.Reader.init(lim, bytes).ok;
}

fn roundTrip(comptime T: type, encode: anytype, decode: anytype, value: T) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var b = Buffer.init(gpa);
    defer b.deinit();
    try encode(&b, value);
    var r = reader(wire.default_limits, b.contents());
    const decoded = try decode(&r, arena.allocator());
    try testing.expectEqualDeep(value, decoded);
    try testing.expectEqual(@as(usize, 0), r.remaining());
}

fn encoded(comptime T: type, encode: anytype, value: T) ![]u8 {
    var b = Buffer.init(gpa);
    errdefer b.deinit();
    try encode(&b, value);
    return b.toOwnedSlice();
}

test "thrift_gen round trips" {
    try roundTrip(common.Identifier, common.encode_Identifier, common.decode_Identifier, 0x123456789);
    try roundTrip(common.State, common.encode_State, common.decode_State, .Ready);
    try roundTrip(common.Empty, common.encode_Empty, common.decode_Empty, .{});
    try roundTrip(sample.Payloads, sample.encode_Payloads, sample.decode_Payloads, F.value.payloads);
    try roundTrip(sample.Mode, sample.encode_Mode, sample.decode_Mode, .Off);
    try roundTrip(sample.Level, sample.encode_Level, sample.decode_Level, .Low);
    try roundTrip(sample.Sample, sample.encode_Sample, sample.decode_Sample, F.value);
    var parent = F.value;
    parent.bytes = null;
    parent.level = .Low;
    try roundTrip(sample.Child, sample.encode_Child, sample.decode_Child, .{ .parent = &parent });
    try roundTrip(sample.Problem, sample.encode_Problem, sample.decode_Problem, .{ .message = "fixture", .code = 12 });
}

test "thrift_gen enums" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var b = Buffer.init(gpa);
    defer b.deinit();
    try wire.writeI32(&b, -12345);
    var r = reader(wire.default_limits, b.contents());
    try testing.expectEqual(@as(sample.Mode, @fromBackingInt(@intCast(-12345))), try sample.decode_Mode(&r, arena.allocator()));
    try roundTrip(sample.Mode, sample.encode_Mode, sample.decode_Mode, @fromBackingInt(@intCast(99)));
    // Apache Thrift Binary protocol, Enum encoding: a big-endian signed i32.
    const on = try encoded(sample.Mode, sample.encode_Mode, .On);
    defer gpa.free(on);
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x11", on);
}

test "thrift_gen mismatched map key" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var b = Buffer.init(gpa);
    defer b.deinit();
    try wire.writeMapHeader(&b, .i64, .list, 0);
    var r = reader(wire.default_limits, b.contents());
    try testing.expectError(error.Decode, sample.decode_Payloads(&r, arena.allocator()));
    try testing.expectEqualDeep(wire.Error{ .type_mismatch = .{ .expected = .i32, .actual = .i64 } }, r.failure.?);
}

test "thrift_gen decoder hardening" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try encoded(sample.Sample, sample.encode_Sample, F.value);
    defer gpa.free(bytes);

    // Fuzz: random and single-byte-mutated inputs never crash (fixed seed).
    var prng = std.Random.DefaultPrng.init(0x7453);
    const random = prng.random();
    var input: [256]u8 = undefined;
    for (0..2000) |trial| {
        const slice = if (trial % 2 == 0) blk: {
            const n = random.uintLessThan(usize, 129);
            random.bytes(input[0..n]);
            break :blk input[0..n];
        } else blk: {
            @memcpy(input[0..bytes.len], bytes);
            input[random.uintLessThan(usize, bytes.len)] = random.int(u8);
            break :blk input[0..bytes.len];
        };
        var r = reader(wire.default_limits, slice);
        _ = sample.decode_Sample(&r, a) catch |e| switch (e) {
            error.Decode => {},
            error.OutOfMemory => return e,
        };
    }

    // An unknown field is skipped and consumed.
    var extended = Buffer.init(gpa);
    defer extended.deinit();
    try extended.addSlice(bytes[0 .. bytes.len - 1]);
    try wire.writeFieldHeader(&extended, .{ .field = .{ .id = 99, .ty = .list } });
    try wire.writeListHeader(&extended, .@"struct", 1);
    try common.encode_Empty(&extended, .{});
    try wire.writeFieldHeader(&extended, .stop);
    var r = reader(wire.default_limits, extended.contents());
    try testing.expectEqualDeep(F.value, try sample.decode_Sample(&r, a));
    try testing.expectEqual(@as(usize, 0), r.remaining());

    // A missing required field is reported by ID.
    var missing = reader(wire.default_limits, "\x00");
    try testing.expectError(error.Decode, sample.decode_Sample(&missing, a));
    try testing.expectEqualDeep(wire.Error{ .missing_required_field = 1 }, missing.failure.?);

    // Every strict prefix is rejected.
    for (0..bytes.len) |len| {
        var p = reader(wire.default_limits, bytes[0..len]);
        try testing.expectError(error.Decode, sample.decode_Sample(&p, a));
    }

    var depth = reader(try wire.limits(1024, 1024, 100, 1), bytes);
    try testing.expectError(error.Decode, sample.decode_Sample(&depth, a));
    try testing.expect(depth.failure.? == .limit_exceeded and depth.failure.?.limit_exceeded.limit == .depth);
    var collection = reader(try wire.limits(1024, 1024, 1, 32), bytes);
    try testing.expectError(error.Decode, sample.decode_Sample(&collection, a));
    try testing.expect(collection.failure.? == .limit_exceeded and collection.failure.?.limit_exceeded.limit == .collection_length);
}

// --- generated service, in process -------------------------------------------

const Handler = struct {
    forgotten: i64 = 0,
    pub fn echo(_: *Handler, _: std.mem.Allocator, args: Example.echo_args) std.mem.Allocator.Error!wire.Result(sample.Sample, Example.echo_exception) {
        return .{ .ok = args.value };
    }
    pub fn get(_: *Handler, _: std.mem.Allocator, args: Example.get_args) std.mem.Allocator.Error!wire.Result(sample.Sample, Example.get_exception) {
        if (args.id == 7) return .{ .err = .{ .problem = .{ .message = "missing", .code = 404 } } };
        var v = F.value;
        v.id = args.id;
        v.child = null;
        return .{ .ok = v };
    }
    pub fn forget(self: *Handler, _: std.mem.Allocator, args: Example.forget_args) std.mem.Allocator.Error!wire.Result(void, Example.forget_exception) {
        if (args.id < 0) return .{ .err = .{ .problem = .{ .message = "negative" } } };
        self.forgotten = args.id;
        return .{ .ok = {} };
    }
    pub fn ping(_: *Handler, _: std.mem.Allocator, _: Example.ping_args) std.mem.Allocator.Error!wire.Result(void, Example.ping_exception) {
        return .{ .ok = {} };
    }
};

/// Calls the dispatcher in process; the reply lives in the client's arena.
const Loopback = struct {
    dispatch: wire.Rpc.Dispatch,
    pub fn call(self: Loopback, a: std.mem.Allocator, request: []const u8) std.mem.Allocator.Error!wire.Result([]const u8, void) {
        const env = wire.Rpc.envelope(wire.default_limits, request);
        const name = if (env == .ok) env.ok.header.name else "";
        const reply = self.dispatch.run(a, name, request) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // the fixture handlers do not fail
        };
        return .{ .ok = reply };
    }
};

test "thrift_gen service exchange" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var handler: Handler = .{};
    const D = Example.Dispatcher(Handler);
    const d: D = .{ .limits = wire.default_limits, .handler = &handler };
    const transport: Loopback = .{ .dispatch = d.dispatch() };
    const lim = wire.default_limits;
    const C = Example.Client;

    const echoed = try C.echo(void, a, lim, transport, true, 1, .{ .value = F.value });
    try testing.expectEqualDeep(F.value, echoed.ok);
    const got = try C.get(void, a, lim, transport, false, 2, .{ .id = 5 });
    try testing.expectEqual(@as(i64, 5), got.ok.id);
    const missing = try C.get(void, a, lim, transport, true, 3, .{ .id = 7 });
    try testing.expectEqualStrings("missing", missing.err.declared.problem.message);
    try testing.expectEqual(@as(?i32, 404), missing.err.declared.problem.code);
    try testing.expect((try C.forget(void, a, lim, transport, true, 4, .{ .id = 9 })) == .ok);
    try testing.expectEqual(@as(i64, 9), handler.forgotten);
    const refused = try C.forget(void, a, lim, transport, true, 5, .{ .id = -1 });
    try testing.expectEqualStrings("negative", refused.err.declared.problem.message);
    try testing.expect((try C.ping(void, a, lim, transport, true, 6, .{})) == .ok);

    // Another service's qualified name is an unknown method.
    var b = Buffer.init(a);
    try wire.writeMessageHeader(&b, .{ .name = "Other:ping", .seqid = 8, .message_type = .call });
    try Example.encode_ping_args(&b, .{});
    const reply = try d.dispatch().run(a, "Other:ping", b.contents());
    var env = wire.Rpc.envelope(lim, reply).ok;
    try testing.expectEqual(wire.MessageType.exception, env.header.message_type);
    const e = try wire.ApplicationException.read(&env.reader);
    try testing.expect(e.code == .unknown_method);
}

// --- generated asynchronous service ------------------------------------------

/// A transport `Call` stand-in: records the completion.
const MockCall = struct {
    arena: std.mem.Allocator,
    name: []const u8,
    request: []const u8,
    generation: u64 = 1,
    replied: ?[]const u8 = null,
    failed: ?anyerror = null,

    pub fn reply(self: *MockCall, bytes: []const u8) void {
        std.debug.assert(self.replied == null and self.failed == null);
        self.replied = bytes;
    }

    pub fn fail(self: *MockCall, err: anyerror) void {
        std.debug.assert(self.replied == null and self.failed == null);
        self.failed = err;
    }

    pub fn replyFor(self: *MockCall, generation: u64, bytes: []const u8) void {
        if (self.generation != generation) return;
        self.reply(bytes);
    }

    pub fn failFor(self: *MockCall, generation: u64, err: anyerror) void {
        if (self.generation != generation) return;
        self.fail(err);
    }
};

const AsyncHandler = struct {
    const D = Example.AsyncDispatcher(AsyncHandler, MockCall);
    sync: Handler = .{},
    /// `get` parks here (an OCaml handler suspending on a long-poll).
    parked: ?struct { reply: *D.get_reply, args: Example.get_args } = null,

    pub fn echo(_: *AsyncHandler, reply: *D.echo_reply, args: Example.echo_args) void {
        reply.ok(args.value);
    }
    pub fn get(self: *AsyncHandler, reply: *D.get_reply, args: Example.get_args) void {
        self.parked = .{ .reply = reply, .args = args };
    }
    pub fn forget(self: *AsyncHandler, reply: *D.forget_reply, args: Example.forget_args) void {
        if (args.id == -2) return reply.fail(error.HandlerFailed);
        switch (self.sync.forget(reply.arena(), args) catch |e| return reply.fail(e)) {
            .ok => reply.ok(),
            .err => |failure| reply.declared(failure),
        }
    }
    pub fn ping(_: *AsyncHandler, reply: *D.ping_reply, _: Example.ping_args) void {
        reply.ok();
    }

    /// Completes the parked `get` as the synchronous handler would.
    fn wake(self: *AsyncHandler) !void {
        const p = self.parked.?;
        self.parked = null;
        switch (try self.sync.get(p.reply.arena(), p.args)) {
            .ok => |v| p.reply.ok(v),
            .err => |failure| p.reply.declared(failure),
        }
    }
};

fn callBytes(a: std.mem.Allocator, name: []const u8, seqid: i32, message_type: wire.MessageType, args: anytype, encode: anytype) ![]const u8 {
    var b = Buffer.init(a);
    try wire.writeMessageHeader(&b, .{ .name = name, .seqid = seqid, .message_type = message_type });
    try encode(&b, args);
    return b.contents();
}

test "thrift_gen async service matches the synchronous dispatcher" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const lim = wire.default_limits;
    var sync_handler: Handler = .{};
    const S = Example.Dispatcher(Handler);
    const s: S = .{ .limits = lim, .handler = &sync_handler };
    var handler: AsyncHandler = .{};
    const d: AsyncHandler.D = .{ .limits = lim, .handler = &handler };
    const dispatch = d.dispatch();

    const requests = [_]struct { name: []const u8, bytes: []const u8 }{
        .{ .name = "Example:echo", .bytes = try callBytes(a, "Example:echo", 1, .call, Example.echo_args{ .value = F.value }, Example.encode_echo_args) },
        .{ .name = "forget", .bytes = try callBytes(a, "forget", 2, .call, Example.forget_args{ .id = 9 }, Example.encode_forget_args) },
        .{ .name = "forget", .bytes = try callBytes(a, "forget", 3, .call, Example.forget_args{ .id = -1 }, Example.encode_forget_args) },
        .{ .name = "Example:ping", .bytes = try callBytes(a, "Example:ping", 4, .call, Example.ping_args{}, Example.encode_ping_args) },
        // Unknown service, unknown method, a non-CALL and bad arguments.
        .{ .name = "Other:ping", .bytes = try callBytes(a, "Other:ping", 5, .call, Example.ping_args{}, Example.encode_ping_args) },
        .{ .name = "nope", .bytes = try callBytes(a, "nope", 6, .call, Example.ping_args{}, Example.encode_ping_args) },
        .{ .name = "ping", .bytes = try callBytes(a, "ping", 7, .reply, Example.ping_args{}, Example.encode_ping_args) },
        .{ .name = "echo", .bytes = try callBytes(a, "echo", 8, .call, Example.ping_args{}, Example.encode_ping_args) },
        .{ .name = "", .bytes = "\x00" },
    };
    for (requests) |r| {
        var call: MockCall = .{ .arena = a, .name = r.name, .request = r.bytes };
        dispatch.run(&call);
        const want = try s.dispatch().run(a, r.name, r.bytes);
        try testing.expectEqualSlices(u8, want, call.replied.?);
    }
    try testing.expectEqual(@as(i64, 9), handler.sync.forgotten);

    // `get` completes later, after other calls were served.
    for ([_]i64{ 5, 7 }, 10..) |id, seqid| {
        const bytes = try callBytes(a, "get", @intCast(seqid), .call, Example.get_args{ .id = id }, Example.encode_get_args);
        var call: MockCall = .{ .arena = a, .name = "get", .request = bytes };
        dispatch.run(&call);
        try testing.expect(call.replied == null and handler.parked != null);
        var ping: MockCall = .{ .arena = a, .name = "ping", .request = requests[3].bytes };
        dispatch.run(&ping);
        try testing.expect(ping.replied != null);
        try handler.wake();
        try testing.expectEqualSlices(u8, try s.dispatch().run(a, "get", bytes), call.replied.?);
    }

    // A handler failure reaches the transport unchanged.
    var failing: MockCall = .{ .arena = a, .name = "forget", .request = try callBytes(a, "forget", 20, .call, Example.forget_args{ .id = -2 }, Example.encode_forget_args) };
    dispatch.run(&failing);
    try testing.expectEqual(@as(?anyerror, error.HandlerFailed), failing.failed);
}

test "thrift_gen async router" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const lim = wire.default_limits;
    var handler: AsyncHandler = .{};
    const d: AsyncHandler.D = .{ .limits = lim, .handler = &handler };
    const R = wire.Rpc.AsyncRouter(MockCall);
    const routes = [_]R.Route{.{ .name = "Example", .dispatch = d.dispatch() }};
    const router: R = .{ .limits = lim, .services = &routes };
    const sync_router: wire.Rpc.Router = .{ .limits = lim, .services = &.{} };
    for ([_][]const u8{ "Example:ping", "Other:ping", "ping" }) |name| {
        const bytes = try callBytes(a, name, 1, .call, Example.ping_args{}, Example.encode_ping_args);
        var call: MockCall = .{ .arena = a, .name = name, .request = bytes };
        router.asDispatch().run(&call);
        var env = wire.Rpc.envelope(lim, call.replied.?).ok;
        if (std.mem.eql(u8, name, "Example:ping")) {
            try testing.expectEqual(wire.MessageType.reply, env.header.message_type);
        } else {
            // No route and no default: unknown method, as `Rpc.Router`.
            try testing.expectEqualSlices(u8, try sync_router.route(a, name, bytes), call.replied.?);
            try testing.expect((try wire.ApplicationException.read(&env.reader)).code == .unknown_method);
        }
    }
}
