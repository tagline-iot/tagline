//! Port of tools/thrift_gen/emitter.ml, emitting **Zig** (PORTING.md D7):
//! Binary-protocol types, codecs and RPC services for a validated IDL
//! document.
//!
//! One generated file per IDL file. It imports only `std` and exposes
//! `Define(wire, imports)`, which returns the namespace of the IDL's types
//! and codecs. `wire` is `src/lib/thrift/wire.zig`. `imports` is a struct of
//! the included files' instantiated namespaces, keyed by include alias. The
//! generated file therefore belongs to no module of its own and can be
//! attached to any build without importing the wire library twice.
//!
//! Generated shapes:
//! - Lists and sets are slices; maps are slices of `tg.Entry(K, V)`.
//!   Strings and binaries are `[]const u8`, copied into the decode arena.
//! - Enums are non-exhaustive `enum(i32)`, so unknown numbers survive
//!   (OCaml `Unknown of int`).
//! - Optional and unqualified fields are `?T = null`; for a struct or
//!   exception type the field is `?*const T` (boxed, so records may recurse).
//!   Required fields hold their value.
//! - `encode_<Name>(b, v)` appends to a `wire.Buffer`.
//!   `decode_<Name>(r, arena)` consumes one value from a `wire.Reader`:
//!   unknown and mistyped fields are skipped, a missing explicitly required
//!   field fails with `missing_required_field`, and container depth and
//!   collection limits apply.
//! - Services are namespaces with the args, result and exception types,
//!   `Dispatcher(H)` (duck-typed synchronous handler `H`),
//!   `AsyncDispatcher(H, Call)` (handlers complete a per-method `<m>_reply`
//!   now or later, over the transport's `Call`), and `Client`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const idl = @import("../../lib/thrift/idl.zig");
const Ast = idl.Ast;
const Resolver = idl.Validate.Resolver;

pub const Error = Allocator.Error || Writer.Error;

// --- names ------------------------------------------------------------------

const keywords = [_][]const u8{
    "addrspace",   "align",     "allowzero",    "and",            "anyframe", "anytype",      "asm",       "break",
    "callconv",    "catch",     "comptime",     "const",          "continue", "defer",        "else",      "enum",
    "errdefer",    "error",     "export",       "extern",         "fn",       "for",          "if",        "inline",
    "linksection", "noalias",   "noinline",     "nosuspend",      "opaque",   "or",           "orelse",    "packed",
    "pub",         "resume",    "return",       "struct",         "suspend",  "switch",       "test",      "threadlocal",
    "try",         "union",     "unreachable",  "var",            "volatile", "while",        "true",      "false",
    "null",        "undefined", "bool",         "void",           "type",     "anyerror",     "anyopaque", "noreturn",
    "isize",       "usize",     "comptime_int", "comptime_float", "c_int",    "c_uint",       "c_long",    "c_ulong",
    "c_short",     "c_ushort",  "c_longlong",   "c_ulonglong",    "c_char",   "c_longdouble", "f16",       "f32",
    "f64",         "f80",       "f128",
};

/// Names the generated file defines itself; IDL names never take them.
const internal = [_][]const u8{ "std", "tg", "tg_wire", "tg_imports", "Support", "Define" };

fn isPrimitiveInt(name: []const u8) bool {
    if (name.len < 2 or (name[0] != 'i' and name[0] != 'u')) return false;
    for (name[1..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn isKeyword(name: []const u8) bool {
    for (keywords) |k| if (std.mem.eql(u8, k, name)) return true;
    return isPrimitiveInt(name);
}

fn isIdentifier(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return !(name.len == 1 and name[0] == '_');
}

/// A field, member or method name as a Zig identifier (`@"..."` when the
/// IDL name is a keyword).
fn writeIdent(w: *Writer, name: []const u8) Writer.Error!void {
    if (isIdentifier(name) and !isKeyword(name)) return w.writeAll(name);
    try w.print("@\"{s}\"", .{name});
}

const Used = std.StringHashMapUnmanaged(void);

/// `reserve`: `base`, else `base_1`, `base_2`, ...
fn reserve(arena: Allocator, used: *Used, base: []const u8) Allocator.Error![]const u8 {
    var suffix: usize = 0;
    while (true) : (suffix += 1) {
        const name = if (suffix == 0) base else try std.fmt.allocPrint(arena, "{s}_{d}", .{ base, suffix });
        if (!used.contains(name)) {
            try used.put(arena, name, {});
            return name;
        }
    }
}

fn reservedSet(arena: Allocator) Allocator.Error!Used {
    var used: Used = .empty;
    for (keywords) |k| try used.put(arena, k, {});
    for (internal) |k| try used.put(arena, k, {});
    return used;
}

/// A clean identifier from arbitrary text (`clean` + leading digit guard).
fn clean(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, name.len);
    for (name, out) |c, *o| o.* = if (std.ascii.isAlphanumeric(c) or c == '_') c else '_';
    if (out.len == 0 or std.ascii.isDigit(out[0])) return std.mem.concat(arena, u8, &.{ "idl_", out });
    return out;
}

/// The generated file's stem for an IDL path: `common.thrift` → `common`.
pub fn stem(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const base = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.');
    return clean(arena, if (dot) |d| (if (d == 0) base else base[0..d]) else base);
}

// --- scopes -----------------------------------------------------------------

const Scope = struct {
    document: *const Ast.Document,
    /// IDL definition name → generated declaration name.
    types: std.StringHashMapUnmanaged([]const u8) = .empty,
    definitions: std.StringHashMapUnmanaged(*const Ast.Definition) = .empty,
    /// Include alias → generated constant name.
    aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Include alias → included document.
    imports: std.StringHashMapUnmanaged(*const Ast.Document) = .empty,
    used: Used,
};

const Emitter = struct {
    arena: Allocator,
    resolver: Resolver,
    scopes: std.AutoHashMapUnmanaged(*const Ast.Document, *Scope) = .empty,
    w: *Writer,
    /// Collection helper functions, emitted after the codecs.
    helpers: Writer.Allocating,
    helper_names: std.StringHashMapUnmanaged([]const u8) = .empty,
    next_helper: usize = 0,

    fn scopeOf(e: *Emitter, doc: *const Ast.Document) Error!*Scope {
        if (e.scopes.get(doc)) |s| return s;
        const s = try e.arena.create(Scope);
        s.* = .{ .document = doc, .used = try reservedSet(e.arena) };
        for (doc.definitions) |*def| {
            try s.definitions.put(e.arena, def.name.value, def);
            try s.types.put(e.arena, def.name.value, try reserve(e.arena, &s.used, try clean(e.arena, def.name.value)));
        }
        for (doc.includes) |inc| {
            const alias = (try stem(e.arena, inc.value));
            const included = e.resolver.resolve(doc.file, inc.value) orelse unreachable; // validated
            try s.aliases.put(e.arena, aliasKey(inc.value), try reserve(e.arena, &s.used, alias));
            try s.imports.put(e.arena, aliasKey(inc.value), included);
        }
        try e.scopes.put(e.arena, doc, s);
        return s;
    }

    /// The included file's basename without its extension (the IDL alias).
    fn aliasKey(path: []const u8) []const u8 {
        const base = std.fs.path.basename(path);
        const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return base;
        return base[0..dot];
    }

    const Lookup = struct { prefix: []const u8, scope: *Scope, local: []const u8 };

    fn lookup(e: *Emitter, scope: *Scope, name: []const u8) Error!Lookup {
        const dot = std.mem.indexOfScalar(u8, name, '.') orelse return .{ .prefix = "", .scope = scope, .local = name };
        const alias = name[0..dot];
        const doc = scope.imports.get(alias) orelse unreachable; // validated
        const prefix = try std.mem.concat(e.arena, u8, &.{ scope.aliases.get(alias).?, "." });
        return .{ .prefix = prefix, .scope = try e.scopeOf(doc), .local = name[dot + 1 ..] };
    }

    fn definition(e: *Emitter, scope: *Scope, name: []const u8) Error!struct { scope: *Scope, def: *const Ast.Definition } {
        const l = try e.lookup(scope, name);
        return .{ .scope = l.scope, .def = l.scope.definitions.get(l.local).? };
    }

    /// The qualified generated name of a named type.
    fn typeName(e: *Emitter, scope: *Scope, name: []const u8) Error![]const u8 {
        const l = try e.lookup(scope, name);
        return std.mem.concat(e.arena, u8, &.{ l.prefix, l.scope.types.get(l.local).? });
    }

    fn codecName(e: *Emitter, scope: *Scope, op: []const u8, name: []const u8) Error![]const u8 {
        const l = try e.lookup(scope, name);
        return std.mem.concat(e.arena, u8, &.{ l.prefix, op, l.scope.types.get(l.local).? });
    }

    const Shape = enum { scalar, @"enum", record, collection };

    /// What a type resolves to through typedefs.
    fn shapeOf(e: *Emitter, scope: *Scope, t: Ast.Type) Error!Shape {
        return switch (t.value) {
            .base => .scalar,
            .list, .set, .map => .collection,
            .named => |n| blk: {
                const d = try e.definition(scope, n);
                break :blk switch (d.def.kind) {
                    .typedef => |inner| try e.shapeOf(d.scope, inner),
                    .@"enum" => .@"enum",
                    .@"struct", .exception => .record,
                    .service => unreachable,
                };
            },
        };
    }

    fn wireType(e: *Emitter, scope: *Scope, t: Ast.Type) Error![]const u8 {
        return switch (t.value) {
            .base => |b| baseWire(b),
            .list => ".list",
            .set => ".set",
            .map => ".map",
            .named => |n| blk: {
                const d = try e.definition(scope, n);
                break :blk switch (d.def.kind) {
                    .typedef => |inner| try e.wireType(d.scope, inner),
                    .@"enum" => ".i32",
                    .@"struct", .exception => ".@\"struct\"",
                    .service => unreachable,
                };
            },
        };
    }

    fn typeExpr(e: *Emitter, scope: *Scope, t: Ast.Type) Error![]const u8 {
        return switch (t.value) {
            .base => |b| baseType(b),
            .named => |n| try e.typeName(scope, n),
            .list, .set => |item| try std.mem.concat(e.arena, u8, &.{ "[]const ", try e.typeExpr(scope, item.*) }),
            .map => |m| try std.fmt.allocPrint(e.arena, "[]const tg.Entry({s}, {s})", .{ try e.typeExpr(scope, m.key.*), try e.typeExpr(scope, m.value.*) }),
        };
    }

    /// The name of a `fn (*tg.Buffer, T) tg.WriteError!void`.
    fn writer(e: *Emitter, scope: *Scope, t: Ast.Type) Error![]const u8 {
        return switch (t.value) {
            .base => |b| baseWriter(b),
            .named => |n| try e.codecName(scope, "encode_", n),
            .list, .set, .map => try e.helper(scope, t, .write),
        };
    }

    /// The name of a `fn (*tg.Reader, tg.Allocator) tg.ReadError!T`.
    fn reader(e: *Emitter, scope: *Scope, t: Ast.Type) Error![]const u8 {
        return switch (t.value) {
            .base => |b| baseReader(b),
            .named => |n| try e.codecName(scope, "decode_", n),
            .list, .set, .map => try e.helper(scope, t, .read),
        };
    }

    const Direction = enum { read, write };

    /// A collection reader or writer helper, emitted once per type.
    fn helper(e: *Emitter, scope: *Scope, t: Ast.Type, dir: Direction) Error![]const u8 {
        const T = try e.typeExpr(scope, t);
        const key = try std.fmt.allocPrint(e.arena, "{s}:{s}", .{ @tagName(dir), T });
        if (e.helper_names.get(key)) |n| return n;
        const name = try std.fmt.allocPrint(e.arena, "tg_{s}_{d}", .{ @tagName(dir), e.next_helper });
        e.next_helper += 1;
        try e.helper_names.put(e.arena, key, name);
        const h = &e.helpers.writer;
        switch (t.value) {
            .list, .set => |item| {
                const kind = if (t.value == .list) "List" else "Set";
                const I = try e.typeExpr(scope, item.*);
                const wire = try e.wireType(scope, item.*);
                switch (dir) {
                    .read => {
                        const f = try e.reader(scope, item.*);
                        try h.print("\n        fn {s}(r: *tg.Reader, arena: tg.Allocator) tg.ReadError!{s} {{\n            return tg.read{s}({s}, r, arena, {s}, {s});\n        }}\n", .{ name, T, kind, I, wire, f });
                    },
                    .write => {
                        const f = try e.writer(scope, item.*);
                        try h.print("\n        fn {s}(b: *tg.Buffer, v: {s}) tg.WriteError!void {{\n            return tg.write{s}({s}, b, {s}, v, {s});\n        }}\n", .{ name, T, kind, I, wire, f });
                    },
                }
            },
            .map => |m| {
                const K = try e.typeExpr(scope, m.key.*);
                const V = try e.typeExpr(scope, m.value.*);
                const kw = try e.wireType(scope, m.key.*);
                const vw = try e.wireType(scope, m.value.*);
                switch (dir) {
                    .read => {
                        const fk = try e.reader(scope, m.key.*);
                        const fv = try e.reader(scope, m.value.*);
                        try h.print("\n        fn {s}(r: *tg.Reader, arena: tg.Allocator) tg.ReadError!{s} {{\n            return tg.readMap({s}, {s}, r, arena, {s}, {s}, {s}, {s});\n        }}\n", .{ name, T, K, V, kw, vw, fk, fv });
                    },
                    .write => {
                        const fk = try e.writer(scope, m.key.*);
                        const fv = try e.writer(scope, m.value.*);
                        try h.print("\n        fn {s}(b: *tg.Buffer, v: {s}) tg.WriteError!void {{\n            return tg.writeMap({s}, {s}, b, {s}, {s}, v, {s}, {s});\n        }}\n", .{ name, T, K, V, kw, vw, fk, fv });
                    },
                }
            },
            else => unreachable,
        }
        return name;
    }

    // --- declarations ---------------------------------------------------------

    fn optional(f: Ast.Field) bool {
        return f.requiredness != .required;
    }

    fn boxed(e: *Emitter, scope: *Scope, f: Ast.Field) Error!bool {
        return optional(f) and try e.shapeOf(scope, f.typ) == .record;
    }

    fn fieldType(e: *Emitter, scope: *Scope, f: Ast.Field) Error![]const u8 {
        const T = try e.typeExpr(scope, f.typ);
        if (!optional(f)) return T;
        if (try e.boxed(scope, f)) return std.mem.concat(e.arena, u8, &.{ "?*const ", T, " = null" });
        return std.mem.concat(e.arena, u8, &.{ "?", T, " = null" });
    }

    fn emitRecordType(e: *Emitter, scope: *Scope, name: []const u8, fields: []const Ast.Field, indent: []const u8) Error!void {
        const w = e.w;
        try w.print("\n{s}pub const {s} = struct {{\n", .{ indent, name });
        for (fields) |f| {
            try w.print("{s}    ", .{indent});
            try writeIdent(w, f.name.value);
            try w.print(": {s},\n", .{try e.fieldType(scope, f)});
        }
        try w.print("{s}}};\n", .{indent});
    }

    fn emitEnum(e: *Emitter, name: []const u8, members: []const Ast.EnumMember) Error!void {
        const w = e.w;
        try w.print("\n        pub const {s} = enum(i32) {{\n", .{name});
        var seen: std.AutoHashMapUnmanaged(i32, []const u8) = .empty;
        var aliases: std.ArrayList(struct { name: []const u8, of: []const u8 }) = .empty;
        for (members) |m| {
            if (seen.get(m.number.value)) |first| {
                try aliases.append(e.arena, .{ .name = m.name.value, .of = first });
                continue;
            }
            try seen.put(e.arena, m.number.value, m.name.value);
            try w.writeAll("            ");
            try writeIdent(w, m.name.value);
            try w.print(" = {d},\n", .{m.number.value});
        }
        try w.writeAll("            _,\n");
        for (aliases.items) |a| {
            try w.writeAll("            pub const ");
            try writeIdent(w, a.name);
            try w.writeAll(": @This() = .");
            try writeIdent(w, a.of);
            try w.writeAll(";\n");
        }
        try w.writeAll("        };\n");
    }

    fn emitRecordEncode(e: *Emitter, scope: *Scope, name: []const u8, fields: []const Ast.Field, indent: []const u8) Error!void {
        const w = e.w;
        try w.print("\n{s}pub fn encode_{s}(b: *tg.Buffer, v: {s}) tg.WriteError!void {{\n", .{ indent, name, name });
        if (fields.len == 0) try w.print("{s}    _ = v;\n", .{indent});
        for (fields) |f| {
            const header = try std.fmt.allocPrint(e.arena, "try tg_wire.writeFieldHeader(b, .{{ .field = .{{ .id = {d}, .ty = {s} }} }});", .{ f.id.value, try e.wireType(scope, f.typ) });
            const enc = try e.writer(scope, f.typ);
            if (optional(f)) {
                try w.print("{s}    if (v.", .{indent});
                try writeIdent(w, f.name.value);
                try w.print(") |x| {{\n{s}        {s}\n{s}        try {s}(b, x{s});\n{s}    }}\n", .{ indent, header, indent, enc, if (try e.boxed(scope, f)) ".*" else "", indent });
            } else {
                try w.print("{s}    {s}\n{s}    try {s}(b, v.", .{ indent, header, indent, enc });
                try writeIdent(w, f.name.value);
                try w.writeAll(");\n");
            }
        }
        try w.print("{s}    try tg_wire.writeFieldHeader(b, .stop);\n{s}}}\n", .{ indent, indent });
    }

    fn emitRecordDecode(e: *Emitter, scope: *Scope, name: []const u8, fields: []const Ast.Field, indent: []const u8) Error!void {
        const w = e.w;
        try w.print("\n{s}pub fn decode_{s}(r: *tg.Reader, arena: tg.Allocator) tg.ReadError!{s} {{\n", .{ indent, name, name });
        if (fields.len == 0) try w.print("{s}    _ = arena;\n", .{indent});
        try w.print("{s}    try r.enter();\n{s}    defer r.leave();\n", .{ indent, indent });
        for (fields, 0..) |f, i| {
            const T = try e.typeExpr(scope, f.typ);
            try w.print("{s}    var v{d}: ?{s}{s} = null;\n", .{ indent, i, if (try e.boxed(scope, f)) "*const " else "", T });
        }
        try w.print("{s}    while (true) {{\n{s}        switch (try r.readFieldHeader()) {{\n{s}            .stop => break,\n{s}            .field => |h| {{\n", .{ indent, indent, indent, indent });
        for (fields, 0..) |f, i| {
            const dec = try e.reader(scope, f.typ);
            const T = try e.typeExpr(scope, f.typ);
            const value = if (try e.boxed(scope, f))
                try std.fmt.allocPrint(e.arena, "try tg.box({s}, arena, try {s}(r, arena))", .{ T, dec })
            else
                try std.fmt.allocPrint(e.arena, "try {s}(r, arena)", .{dec});
            try w.print("{s}                if (h.id == {d} and h.ty == {s}) {{\n{s}                    v{d} = {s};\n{s}                    continue;\n{s}                }}\n", .{ indent, f.id.value, try e.wireType(scope, f.typ), indent, i, value, indent, indent });
        }
        try w.print("{s}                try r.skip(h.ty);\n{s}            }},\n{s}        }}\n{s}    }}\n", .{ indent, indent, indent, indent });
        try w.print("{s}    return .{{", .{indent});
        if (fields.len == 0) try w.writeAll("};\n") else {
            try w.writeAll("\n");
            for (fields, 0..) |f, i| {
                try w.print("{s}        .", .{indent});
                try writeIdent(w, f.name.value);
                if (optional(f))
                    try w.print(" = v{d},\n", .{i})
                else
                    try w.print(" = v{d} orelse return r.fail(.{{ .missing_required_field = {d} }}),\n", .{ i, f.id.value });
            }
            try w.print("{s}    }};\n", .{indent});
        }
        try w.print("{s}}}\n", .{indent});
    }

    fn emitDocument(e: *Emitter, scope: *Scope) Error!void {
        const w = e.w;
        const doc = scope.document;
        // Types.
        for (doc.definitions) |def| {
            const name = scope.types.get(def.name.value).?;
            switch (def.kind) {
                .typedef => |t| try w.print("\n        pub const {s} = {s};\n", .{ name, try e.typeExpr(scope, t) }),
                .@"enum" => |members| try e.emitEnum(name, members),
                .@"struct", .exception => |fields| try e.emitRecordType(scope, name, fields, "        "),
                .service => {},
            }
        }
        // Codecs.
        for (doc.definitions) |def| {
            const name = scope.types.get(def.name.value).?;
            switch (def.kind) {
                .typedef => |t| {
                    try w.print("\n        pub fn encode_{s}(b: *tg.Buffer, v: {s}) tg.WriteError!void {{\n            return {s}(b, v);\n        }}\n", .{ name, name, try e.writer(scope, t) });
                    try w.print("\n        pub fn decode_{s}(r: *tg.Reader, arena: tg.Allocator) tg.ReadError!{s} {{\n            return {s}(r, arena);\n        }}\n", .{ name, name, try e.reader(scope, t) });
                },
                .@"enum" => {
                    try w.print("\n        pub fn encode_{s}(b: *tg.Buffer, v: {s}) tg.WriteError!void {{\n            return tg_wire.writeI32(b, @intFromEnum(v));\n        }}\n", .{ name, name });
                    try w.print("\n        pub fn decode_{s}(r: *tg.Reader, arena: tg.Allocator) tg.ReadError!{s} {{\n            _ = arena;\n            return @enumFromInt(try r.readI32());\n        }}\n", .{ name, name });
                },
                .@"struct", .exception => |fields| {
                    try e.emitRecordEncode(scope, name, fields, "        ");
                    try e.emitRecordDecode(scope, name, fields, "        ");
                },
                .service => {},
            }
        }
        // Services.
        for (doc.definitions) |def| switch (def.kind) {
            .service => |methods| try e.emitService(scope, scope.types.get(def.name.value).?, def.name.value, methods),
            else => {},
        };
    }

    // --- services ---------------------------------------------------------------

    const Rpc = struct {
        wire_name: []const u8,
        args: []const u8,
        reply: []const u8,
        exception: []const u8,
        /// The completion type of `AsyncDispatcher` for this method.
        responder: []const u8,
        reply_fields: []const Ast.Field,
        throws: []const Ast.Field,
        returns: ?Ast.Type,
    };

    fn emitService(e: *Emitter, scope: *Scope, module: []const u8, service_name: []const u8, methods: []const Ast.Method) Error!void {
        const w = e.w;
        // Nested names must not shadow the document's own declarations.
        var used = try scope.used.clone(e.arena);
        const client = try reserve(e.arena, &used, "Client");
        const dispatcher = try reserve(e.arena, &used, "Dispatcher");
        const async_dispatcher = try reserve(e.arena, &used, "AsyncDispatcher");
        var rpcs: std.ArrayList(Rpc) = .empty;
        for (methods) |m| {
            const base = try clean(e.arena, m.name.value);
            var reply_fields: std.ArrayList(Ast.Field) = .empty;
            if (m.returns) |t| try reply_fields.append(e.arena, .{ .id = .{ .value = 0, .at = m.name.at }, .requiredness = .optional, .typ = t, .name = .{ .value = "success", .at = m.name.at } });
            const throws = try e.arena.alloc(Ast.Field, m.throws.len);
            for (m.throws, throws) |t, *o| {
                o.* = t;
                o.requiredness = .optional;
            }
            try reply_fields.appendSlice(e.arena, throws);
            try rpcs.append(e.arena, .{
                .wire_name = m.name.value,
                .args = try reserve(e.arena, &used, try std.mem.concat(e.arena, u8, &.{ base, "_args" })),
                .reply = try reserve(e.arena, &used, try std.mem.concat(e.arena, u8, &.{ base, "_result" })),
                .exception = try reserve(e.arena, &used, try std.mem.concat(e.arena, u8, &.{ base, "_exception" })),
                .responder = try reserve(e.arena, &used, try std.mem.concat(e.arena, u8, &.{ base, "_reply" })),
                .reply_fields = reply_fields.items,
                .throws = throws,
                .returns = m.returns,
            });
        }
        const in = "            ";
        try w.print("\n        pub const {s} = struct {{\n", .{module});
        for (rpcs.items, methods) |rpc, m| {
            try e.emitRecordType(scope, rpc.args, m.arguments, in);
            try e.emitRecordType(scope, rpc.reply, rpc.reply_fields, in);
            try w.print("\n{s}pub const {s} = union(enum) {{\n", .{ in, rpc.exception });
            for (rpc.throws) |t| {
                try w.print("{s}    ", .{in});
                try writeIdent(w, t.name.value);
                try w.print(": {s},\n", .{try e.typeExpr(scope, t.typ)});
            }
            try w.print("{s}}};\n", .{in});
        }
        for (rpcs.items, methods) |rpc, m| {
            try e.emitRecordEncode(scope, rpc.args, m.arguments, in);
            try e.emitRecordDecode(scope, rpc.args, m.arguments, in);
            try e.emitRecordEncode(scope, rpc.reply, rpc.reply_fields, in);
            try e.emitRecordDecode(scope, rpc.reply, rpc.reply_fields, in);
        }
        try e.emitDispatcher(scope, dispatcher, service_name, rpcs.items, methods);
        try e.emitAsyncDispatcher(scope, async_dispatcher, service_name, rpcs.items, methods);
        try e.emitClient(scope, client, service_name, rpcs.items, methods);
        try w.writeAll("        };\n");
    }

    fn returnType(e: *Emitter, scope: *Scope, rpc: Rpc) Error![]const u8 {
        return if (rpc.returns) |t| e.typeExpr(scope, t) else "void";
    }

    /// The value stored into an optional result field: boxed for records.
    fn boxExpr(e: *Emitter, scope: *Scope, f: Ast.Field, value: []const u8) Error![]const u8 {
        if (try e.boxed(scope, f)) return std.fmt.allocPrint(e.arena, "try tg.box({s}, arena, {s})", .{ try e.typeExpr(scope, f.typ), value });
        return value;
    }

    fn emitDispatcher(e: *Emitter, scope: *Scope, name: []const u8, service_name: []const u8, rpcs: []const Rpc, methods: []const Ast.Method) Error!void {
        const w = e.w;
        try w.print(
            \\
            \\            /// Serves `H`, which has one method per RPC:
            \\            /// `fn (self: *H, arena: Allocator, args: <m>_args) !tg.Result(T, <m>_exception)`; an error is a handler failure (see `Rpc.Dispatch`).
            \\            /// Accepts an unqualified method name or one qualified by "{s}".
            \\            pub fn {s}(comptime H: type) type {{
            \\                return struct {{
            \\                    const Self = @This();
            \\                    limits: tg_wire.Limits,
            \\                    handler: *H,
            \\
            \\                    const Call = struct {{ self: *const Self, name: []const u8 }};
            \\
            \\                    pub fn dispatch(self: *const Self) tg_wire.Rpc.Dispatch {{
            \\                        return .{{ .ctx = self, .call = call }};
            \\                    }}
            \\
            \\                    fn call(ctx: *const anyopaque, gpa: tg.Allocator, name: []const u8, request: []const u8) anyerror![]u8 {{
            \\                        const c: Call = .{{ .self = @ptrCast(@alignCast(ctx)), .name = name }};
            \\                        return tg_wire.Rpc.dispatch(gpa, c.self.limits, request, .{{ .ctx = &c, .handle = handle }});
            \\                    }}
            \\
            \\                    fn handle(ctx: *const anyopaque, gpa: tg.Allocator, _: []const u8, r: *tg.Reader, body: *tg.Buffer) anyerror!tg.Result(void, tg_wire.ApplicationException.Code) {{
            \\                        const c: *const Call = @ptrCast(@alignCast(ctx));
            \\                        const parts = tg_wire.Rpc.nameParts(c.name);
            \\                        if (parts.service) |s| if (!std.mem.eql(u8, s, "{s}")) return .{{ .err = tg_wire.Rpc.unknown(r) }};
            \\                        var arena_state = std.heap.ArenaAllocator.init(gpa);
            \\                        defer arena_state.deinit();
            \\                        const arena = arena_state.allocator();
            \\
        , .{ service_name, name, service_name });
        if (rpcs.len == 0) try w.writeAll("                        _ = arena;\n                        _ = body;\n");
        for (rpcs, methods) |rpc, m| {
            try w.print("                        if (std.mem.eql(u8, parts.method, \"{s}\")) {{\n", .{rpc.wire_name});
            try w.print("                            const args = (try tg_wire.Rpc.decodeArgs({s}, r, arena, decode_{s})) orelse return .{{ .err = .protocol_error }};\n", .{ rpc.args, rpc.args });
            try w.print("                            const response: {s} = switch (try c.self.handler.", .{rpc.reply});
            try writeIdent(w, m.name.value);
            try w.writeAll("(arena, args)) {\n");
            if (rpc.returns != null)
                try w.print("                                .ok => |value| .{{ .success = {s} }},\n", .{try e.boxExpr(scope, rpc.reply_fields[0], "value")})
            else
                try w.writeAll("                                .ok => .{},\n");
            try w.writeAll("                                .err => |failure| switch (failure) {\n");
            for (rpc.throws) |t| {
                try w.writeAll("                                    .");
                try writeIdent(w, t.name.value);
                try w.writeAll(" => |value| .{ .");
                try writeIdent(w, t.name.value);
                try w.print(" = {s} }},\n", .{try e.boxExpr(scope, t, "value")});
            }
            try w.writeAll("                                },\n                            };\n");
            try w.print("                            try encode_{s}(body, response);\n                            return .{{ .ok = {{}} }};\n                        }}\n", .{rpc.reply});
        }
        try w.writeAll("                        return .{ .err = tg_wire.Rpc.unknown(r) };\n                    }\n                };\n            }\n");
    }

    fn emitAsyncDispatcher(e: *Emitter, scope: *Scope, name: []const u8, service_name: []const u8, rpcs: []const Rpc, methods: []const Ast.Method) Error!void {
        const w = e.w;
        try w.print(
            \\
            \\            /// Serves `H` asynchronously over the transport's in-flight `Call`
            \\            /// (see `Rpc.AsyncDispatch`). `H` has one method per RPC:
            \\            /// `fn (self: *H, reply: *<m>_reply, args: <m>_args) void`. The handler
            \\            /// completes `reply` exactly once, now or later, with `ok`, `declared`
            \\            /// or `fail`, unless the call was cancelled. `reply` and `args` live in
            \\            /// the call's arena until then. Accepts an unqualified method name or
            \\            /// one qualified by "{s}".
            \\            pub fn {s}(comptime H: type, comptime Call: type) type {{
            \\                return struct {{
            \\                    const Self = @This();
            \\                    limits: tg_wire.Limits,
            \\                    handler: *H,
            \\
            \\                    pub const Responder = tg_wire.Rpc.Responder(Call);
            \\
        , .{ service_name, name });
        for (rpcs, methods) |rpc, m| {
            const T = try e.returnType(scope, rpc);
            try w.print(
                \\
                \\                    pub const {s} = struct {{
                \\                        responder: Responder,
                \\
                \\                        pub fn arena(self: *const @This()) tg.Allocator {{
                \\                            return self.responder.arena();
                \\                        }}
                \\
                \\                        /// The transport's request, for registering cancellation. Complete through
                \\                        /// this reply object; it rejects completions from a reused request slot.
                \\                        pub fn call(self: *const @This()) *Call {{
                \\                            return self.responder.call;
                \\                        }}
                \\
                \\                        pub fn fail(self: *const @This(), err: anyerror) void {{
                \\                            self.responder.fail(err);
                \\                        }}
                \\
                \\
            , .{rpc.responder});
            if (rpc.returns != null) {
                try w.print("                        pub fn ok(self: *const @This(), value: {s}) void {{\n", .{T});
                try w.print("                            const response: {s} = .{{ .success = {s} }};\n", .{ rpc.reply, try e.boxResponder(scope, rpc.reply_fields[0], "value") });
            } else {
                try w.writeAll("                        pub fn ok(self: *const @This()) void {\n");
                try w.print("                            const response: {s} = .{{}};\n", .{rpc.reply});
            }
            try w.print("                            self.responder.reply(encode_{s}, response);\n                        }}\n\n", .{rpc.reply});
            try w.print("                        pub fn declared(self: *const @This(), failure: {s}) void {{\n", .{rpc.exception});
            if (rpc.throws.len == 0) {
                try w.writeAll("                            _ = self;\n                            switch (failure) {}\n");
            } else {
                try w.print("                            const response: {s} = switch (failure) {{\n", .{rpc.reply});
                for (rpc.throws) |t| {
                    try w.writeAll("                                .");
                    try writeIdent(w, t.name.value);
                    try w.writeAll(" => |value| .{ .");
                    try writeIdent(w, t.name.value);
                    try w.print(" = {s} }},\n", .{try e.boxResponder(scope, t, "value")});
                }
                try w.print("                            }};\n                            self.responder.reply(encode_{s}, response);\n", .{rpc.reply});
            }
            try w.writeAll("                        }\n                    };\n");
            _ = m;
        }
        try w.print(
            \\
            \\                    pub fn dispatch(self: *const Self) tg_wire.Rpc.AsyncDispatch(Call) {{
            \\                        return .{{ .ctx = self, .start = start }};
            \\                    }}
            \\
            \\                    fn start(ctx: *const anyopaque, c: *Call) void {{
            \\                        const self: *const Self = @ptrCast(@alignCast(ctx));
            \\                        var begun = tg_wire.Rpc.beginCall(Call, self.limits, c) orelse return;
            \\                        const parts = tg_wire.Rpc.nameParts(c.name);
            \\                        if (parts.service) |s| if (!std.mem.eql(u8, s, "{s}")) return begun.responder.application(tg_wire.Rpc.unknown(&begun.reader));
            \\
        , .{service_name});
        for (rpcs, methods) |rpc, m| {
            try w.print("                        if (std.mem.eql(u8, parts.method, \"{s}\")) {{\n", .{rpc.wire_name});
            try w.print("                            const args = (tg_wire.Rpc.decodeArgs({s}, &begun.reader, c.arena, decode_{s}) catch |err| return begun.responder.fail(err)) orelse return begun.responder.application(.protocol_error);\n", .{ rpc.args, rpc.args });
            try w.print("                            const reply = c.arena.create({s}) catch |err| return begun.responder.fail(err);\n", .{rpc.responder});
            try w.writeAll("                            reply.* = .{ .responder = begun.responder };\n                            self.handler.");
            try writeIdent(w, m.name.value);
            try w.writeAll("(reply, args);\n                            return;\n                        }\n");
        }
        try w.writeAll("                        begun.responder.application(tg_wire.Rpc.unknown(&begun.reader));\n                    }\n                };\n            }\n");
    }

    /// `boxExpr` for a `Responder` method: an allocation failure fails the call.
    fn boxResponder(e: *Emitter, scope: *Scope, f: Ast.Field, value: []const u8) Error![]const u8 {
        if (try e.boxed(scope, f)) return std.fmt.allocPrint(e.arena, "tg.box({s}, self.arena(), {s}) catch |err| return self.responder.fail(err)", .{ try e.typeExpr(scope, f.typ), value });
        return value;
    }

    fn emitClient(e: *Emitter, scope: *Scope, name: []const u8, service_name: []const u8, rpcs: []const Rpc, methods: []const Ast.Method) Error!void {
        const w = e.w;
        try w.print(
            \\
            \\            /// Unframed RPC clients over `transport.call(gpa, request)`, which
            \\            /// returns `Allocator.Error!tg.Result([]const u8, Transport)`. Reply
            \\            /// values live in `gpa`: pass an arena. `multiplexed` (OCaml's
            \\            /// default) prefixes the service name.
            \\            pub const {s} = struct {{
            \\
        , .{name});
        for (rpcs, methods) |rpc, m| {
            const R = try e.returnType(scope, rpc);
            try w.writeAll("                pub fn ");
            try writeIdent(w, m.name.value);
            try w.print("(comptime Transport: type, gpa: tg.Allocator, limits: tg_wire.Limits, transport: anytype, multiplexed: bool, seqid: i32, args: {s}) tg.Allocator.Error!tg.Result({s}, tg_wire.Rpc.ClientError({s}, Transport)) {{\n", .{ rpc.args, R, rpc.exception });
            try w.print("                    const Out = tg.Result({s}, tg_wire.Rpc.ClientError({s}, Transport));\n", .{ R, rpc.exception });
            try w.print("                    const Args = struct {{\n                        v: {s},\n                        pub fn write(self: @This(), b: *tg.Buffer) tg.WriteError!void {{\n                            return encode_{s}(b, self.v);\n                        }}\n                    }};\n", .{ rpc.args, rpc.args });
            try w.writeAll("                    const Reply = struct {\n                        pub fn read(_: @This(), r: *tg.Reader, arena: tg.Allocator) tg.ReadError!Out {\n");
            try w.print("                            const response = try decode_{s}(r, arena);\n", .{rpc.reply});
            if (rpc.reply_fields.len == 0) {
                try w.writeAll("                            _ = response;\n                            return .{ .ok = {} };\n");
            } else {
                if (rpc.reply_fields.len >= 2) {
                    try w.writeAll("                            var present: usize = 0;\n");
                    for (rpc.reply_fields) |f| {
                        try w.writeAll("                            if (response.");
                        try writeIdent(w, f.name.value);
                        try w.writeAll(" != null) present += 1;\n");
                    }
                    try w.writeAll("                            if (present > 1) return .{ .err = .invalid_reply };\n");
                }
                for (rpc.reply_fields, 0..) |f, i| {
                    const deref = if (try e.boxed(scope, f)) ".*" else "";
                    try w.writeAll("                            if (response.");
                    try writeIdent(w, f.name.value);
                    if (i == 0 and rpc.returns != null) {
                        try w.print(") |x| return .{{ .ok = x{s} }};\n", .{deref});
                    } else {
                        try w.writeAll(") |x| return .{ .err = .{ .declared = .{ .");
                        try writeIdent(w, f.name.value);
                        try w.print(" = x{s} }} }} }};\n", .{deref});
                    }
                }
                if (rpc.returns != null)
                    try w.writeAll("                            return .{ .err = .{ .application = .{ .message = null, .code = .missing_result } } };\n")
                else
                    try w.writeAll("                            return .{ .ok = {} };\n");
            }
            try w.writeAll("                        }\n                    };\n");
            try w.print("                    const name = if (multiplexed) \"{s}:{s}\" else \"{s}\";\n", .{ service_name, rpc.wire_name, rpc.wire_name });
            try w.print("                    return tg_wire.Rpc.invoke({s}, {s}, Transport, gpa, limits, transport, seqid, name, Args{{ .v = args }}, Reply{{}});\n                }}\n", .{ R, rpc.exception });
        }
        try w.writeAll("            };\n");
    }
};

fn baseType(b: Ast.Base) []const u8 {
    return switch (b) {
        .bool => "bool",
        .byte => "i8",
        .i16 => "i16",
        .i32 => "i32",
        .i64 => "i64",
        .double => "f64",
        .string, .binary => "[]const u8",
    };
}

fn baseWire(b: Ast.Base) []const u8 {
    return switch (b) {
        .bool => ".bool",
        .byte => ".byte",
        .i16 => ".i16",
        .i32 => ".i32",
        .i64 => ".i64",
        .double => ".double",
        .string, .binary => ".string",
    };
}

fn baseWriter(b: Ast.Base) []const u8 {
    return switch (b) {
        .bool => "tg.wBool",
        .byte => "tg.wByte",
        .i16 => "tg.wI16",
        .i32 => "tg.wI32",
        .i64 => "tg.wI64",
        .double => "tg.wDouble",
        .string, .binary => "tg.wString",
    };
}

fn baseReader(b: Ast.Base) []const u8 {
    return switch (b) {
        .bool => "tg.rBool",
        .byte => "tg.rByte",
        .i16 => "tg.rI16",
        .i32 => "tg.rI32",
        .i64 => "tg.rI64",
        .double => "tg.rDouble",
        .string, .binary => "tg.rString",
    };
}

const file_header =
    \\//! Generated by thrift_gen from {s}. Do not edit.
    \\//!
    \\//! Thrift Binary types and codecs. `Define(wire, imports)` instantiates
    \\//! them over `src/lib/thrift/wire.zig`; `imports` maps each include alias
    \\//! to its instantiated namespace. See tools/thrift_gen/emitter.zig.
    \\
    \\const std = @import("std");
    \\
    \\pub fn Define(comptime tg_wire: type, comptime tg_imports: anytype) type {{
    \\
;

const support =
    \\
    \\fn Support(comptime wire: type) type {
    \\    return struct {
    \\        pub const Allocator = std.mem.Allocator;
    \\        pub const Buffer = wire.Buffer;
    \\        pub const Reader = wire.Reader;
    \\        pub const ReadError = wire.ReadError;
    \\        pub const WriteError = Allocator.Error;
    \\        pub const Result = wire.Result;
    \\
    \\        pub fn Entry(comptime K: type, comptime V: type) type {
    \\            return struct { key: K, value: V };
    \\        }
    \\
    \\        pub fn box(comptime T: type, arena: Allocator, value: T) Allocator.Error!*const T {
    \\            const p = try arena.create(T);
    \\            p.* = value;
    \\            return p;
    \\        }
    \\
    \\        fn expect(r: *Reader, expected: wire.WireType, actual: wire.WireType) wire.DecodeError!void {
    \\            if (expected != actual) return r.fail(.{ .type_mismatch = .{ .expected = expected, .actual = actual } });
    \\        }
    \\
    \\        fn readItems(comptime T: type, r: *Reader, arena: Allocator, count: usize, comptime item: fn (*Reader, Allocator) ReadError!T) ReadError![]const T {
    \\            const items = try arena.alloc(T, count);
    \\            for (items) |*x| x.* = try item(r, arena);
    \\            return items;
    \\        }
    \\
    \\        pub fn readList(comptime T: type, r: *Reader, arena: Allocator, element: wire.WireType, comptime item: fn (*Reader, Allocator) ReadError!T) ReadError![]const T {
    \\            try r.enter();
    \\            defer r.leave();
    \\            const h = try r.readListHeader();
    \\            try expect(r, element, h.element);
    \\            return readItems(T, r, arena, h.count, item);
    \\        }
    \\
    \\        pub fn readSet(comptime T: type, r: *Reader, arena: Allocator, element: wire.WireType, comptime item: fn (*Reader, Allocator) ReadError!T) ReadError![]const T {
    \\            try r.enter();
    \\            defer r.leave();
    \\            const h = try r.readSetHeader();
    \\            try expect(r, element, h.element);
    \\            return readItems(T, r, arena, h.count, item);
    \\        }
    \\
    \\        pub fn readMap(comptime K: type, comptime V: type, r: *Reader, arena: Allocator, key: wire.WireType, value: wire.WireType, comptime rk: fn (*Reader, Allocator) ReadError!K, comptime rv: fn (*Reader, Allocator) ReadError!V) ReadError![]const Entry(K, V) {
    \\            try r.enter();
    \\            defer r.leave();
    \\            const h = try r.readMapHeader();
    \\            try expect(r, key, h.key);
    \\            try expect(r, value, h.value);
    \\            const items = try arena.alloc(Entry(K, V), h.count);
    \\            for (items) |*x| {
    \\                const k = try rk(r, arena);
    \\                x.* = .{ .key = k, .value = try rv(r, arena) };
    \\            }
    \\            return items;
    \\        }
    \\
    \\        pub fn writeList(comptime T: type, b: *Buffer, element: wire.WireType, items: []const T, comptime item: fn (*Buffer, T) WriteError!void) WriteError!void {
    \\            try wire.writeListHeader(b, element, items.len);
    \\            for (items) |x| try item(b, x);
    \\        }
    \\
    \\        pub fn writeSet(comptime T: type, b: *Buffer, element: wire.WireType, items: []const T, comptime item: fn (*Buffer, T) WriteError!void) WriteError!void {
    \\            try wire.writeSetHeader(b, element, items.len);
    \\            for (items) |x| try item(b, x);
    \\        }
    \\
    \\        pub fn writeMap(comptime K: type, comptime V: type, b: *Buffer, key: wire.WireType, value: wire.WireType, entries: []const Entry(K, V), comptime wk: fn (*Buffer, K) WriteError!void, comptime wv: fn (*Buffer, V) WriteError!void) WriteError!void {
    \\            try wire.writeMapHeader(b, key, value, entries.len);
    \\            for (entries) |x| {
    \\                try wk(b, x.key);
    \\                try wv(b, x.value);
    \\            }
    \\        }
    \\
    \\        pub fn rBool(r: *Reader, _: Allocator) ReadError!bool {
    \\            return r.readBool();
    \\        }
    \\        pub fn rByte(r: *Reader, _: Allocator) ReadError!i8 {
    \\            return r.readByte();
    \\        }
    \\        pub fn rI16(r: *Reader, _: Allocator) ReadError!i16 {
    \\            return r.readI16();
    \\        }
    \\        pub fn rI32(r: *Reader, _: Allocator) ReadError!i32 {
    \\            return r.readI32();
    \\        }
    \\        pub fn rI64(r: *Reader, _: Allocator) ReadError!i64 {
    \\            return r.readI64();
    \\        }
    \\        pub fn rDouble(r: *Reader, _: Allocator) ReadError!f64 {
    \\            return r.readDouble();
    \\        }
    \\        /// Copied into the arena: decoded values never borrow the input.
    \\        pub fn rString(r: *Reader, arena: Allocator) ReadError![]const u8 {
    \\            return arena.dupe(u8, try r.readString());
    \\        }
    \\        pub fn wBool(b: *Buffer, v: bool) WriteError!void {
    \\            return wire.writeBool(b, v);
    \\        }
    \\        pub fn wByte(b: *Buffer, v: i8) WriteError!void {
    \\            return wire.writeByte(b, v);
    \\        }
    \\        pub fn wI16(b: *Buffer, v: i16) WriteError!void {
    \\            return wire.writeI16(b, v);
    \\        }
    \\        pub fn wI32(b: *Buffer, v: i32) WriteError!void {
    \\            return wire.writeI32(b, v);
    \\        }
    \\        pub fn wI64(b: *Buffer, v: i64) WriteError!void {
    \\            return wire.writeI64(b, v);
    \\        }
    \\        pub fn wDouble(b: *Buffer, v: f64) WriteError!void {
    \\            return wire.writeDouble(b, v);
    \\        }
    \\        pub fn wString(b: *Buffer, v: []const u8) WriteError!void {
    \\            return wire.writeString(b, v);
    \\        }
    \\    };
    \\}
    \\
;

/// `emit`: the generated Zig source for `doc`, in `arena`. The resolver
/// must be the one the document was validated with.
pub fn emit(arena: Allocator, resolver: Resolver, doc: *const Ast.Document) Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    var body: Writer.Allocating = .init(arena);
    var e: Emitter = .{ .arena = arena, .resolver = resolver, .w = &body.writer, .helpers = .init(arena) };
    const scope = try e.scopeOf(doc);
    try e.emitDocument(scope);
    const w = &out.writer;
    try w.print(file_header, .{std.fs.path.basename(doc.file)});
    if (doc.includes.len == 0) try w.writeAll("    _ = tg_imports;\n");
    try w.writeAll("    return struct {\n        const tg = Support(tg_wire);\n");
    for (doc.includes) |inc| {
        const key = Emitter.aliasKey(inc.value);
        try w.print("        const {s} = tg_imports.{s};\n", .{ scope.aliases.get(key).?, key });
    }
    try w.writeAll(body.written());
    try w.writeAll(e.helpers.written());
    try w.writeAll("    };\n}\n");
    try w.writeAll(support);
    return out.written();
}

// PORT STATUS
// source: tools/thrift_gen/emitter.ml (+ .mli)
// status: complete
// deviations: emits Zig (D7), not OCaml: one self-contained file per IDL
//   exposing `Define(wire, imports)`; enums are non-exhaustive `enum(i32)`
//   (duplicate numbers become alias decls); optional record-typed fields are
//   boxed (`?*const T`); handlers are duck-typed `Dispatcher(H)` instead of
//   a first-class module, plus `AsyncDispatcher(H, Call)` for handlers that
//   complete later (OCaml handlers suspend in their fiber); the client takes a comptime `Transport` and any
//   `transport` with `call(gpa, request)`; names keep their IDL spelling
//   (keywords quoted with @"..."), with collisions resolved by `_N`
//   suffixes as in OCaml's `reserve`.
