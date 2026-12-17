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
pub fn run(arena: Allocator, io: Io, args: []const []const u8, stdout: *Io.Writer, message: *[]const u8) Allocator.Error!bool {
    var l: Loader = .{ .arena = arena, .io = io };
    const ok = blk: {
        if (args.len == 2 and std.mem.eql(u8, args[1], "--help") or
            args.len == 3 and std.mem.eql(u8, args[2], "--help") and (std.mem.eql(u8, args[1], "zig") or std.mem.eql(u8, args[1], "compat")))
        {
            stdout.print("{s}\n", .{usage}) catch {};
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
    stdout.interface.flush() catch {};
    if (ok) return 0;
    var err_buf: [512]u8 = undefined;
    var stderr = Io.File.stderr().writer(init.io, &err_buf);
    stderr.interface.print("{s}\n", .{message}) catch {};
    stderr.interface.flush() catch {};
    return 1;
}

// PORT STATUS
// source: tools/thrift_gen/thrift_gen.ml
// status: complete
// deviations: the `ocaml` command is `zig` (D7); output files are
//   `<stem>.zig`; IO goes through std.Io with failures reported as
//   "<operation> <path>: <error name>".
