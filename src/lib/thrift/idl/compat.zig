//! Compare two validated snapshots of the Tagline IDL.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const Resolver = @import("validate.zig").Resolver;
const filename = @import("../../compat/filename.zig");

pub const Entry = struct { key: []const u8, document: *const ast.Document };

/// Document keys are unique paths relative to the snapshot root. `resolve`
/// is the same include resolver used to validate the snapshot.
pub const Schema = struct {
    documents: []const Entry,
    resolve: Resolver,
};

/// Removals are located in the old snapshot. Other changes are located in
/// the new snapshot.
pub const Change = struct {
    at: ast.Location,
    message: []const u8,

    /// `file:line:column: message` (OCaml `to_string`).
    pub fn format(self: Change, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{s}:{d}:{d}: {s}", .{ self.at.file, self.at.line, self.at.column, self.message });
    }
};

const Shape = union(enum) {
    scalar: ast.Base,
    reference: struct { file: []const u8, name: []const u8 },
    sequence: *const Shape,
    unique: *const Shape,
    dictionary: struct { key: *const Shape, value: *const Shape },

    fn same(left: Shape, right: Shape) bool {
        return switch (left) {
            .scalar => |b| right == .scalar and right.scalar == b,
            .reference => |r| right == .reference and std.mem.eql(u8, r.file, right.reference.file) and std.mem.eql(u8, r.name, right.reference.name),
            .sequence => |s| right == .sequence and same(s.*, right.sequence.*),
            .unique => |s| right == .unique and same(s.*, right.unique.*),
            .dictionary => |d| right == .dictionary and same(d.key.*, right.dictionary.key.*) and same(d.value.*, right.dictionary.value.*),
        };
    }
};

const Expander = struct {
    arena: Allocator,
    schema: Schema,
    /// document file → snapshot key (last entry wins, as OCaml `Paths.add`)
    paths: std.StringHashMapUnmanaged([]const u8),

    fn init(arena: Allocator, schema: Schema) Allocator.Error!Expander {
        var paths: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (schema.documents) |entry| try paths.put(arena, entry.document.file, entry.key);
        return .{ .arena = arena, .schema = schema, .paths = paths };
    }

    fn box(self: *const Expander, shape: Shape) Allocator.Error!*const Shape {
        const ptr = try self.arena.create(Shape);
        ptr.* = shape;
        return ptr;
    }

    fn expand(self: *const Expander, document: *const ast.Document, typ: ast.Type) Allocator.Error!Shape {
        switch (typ.value) {
            .base => |b| return .{ .scalar = b },
            .list => |item| return .{ .sequence = try self.box(try self.expand(document, item.*)) },
            .set => |item| return .{ .unique = try self.box(try self.expand(document, item.*)) },
            .map => |m| return .{ .dictionary = .{
                .key = try self.box(try self.expand(document, m.key.*)),
                .value = try self.box(try self.expand(document, m.value.*)),
            } },
            .named => |name| {
                var target = document;
                var local = name;
                if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
                    const prefix = name[0..dot];
                    local = name[dot + 1 ..];
                    target = for (document.includes) |include| {
                        const stem = filename.removeExtension(filename.basename(include.value));
                        if (std.mem.eql(u8, prefix, stem)) {
                            if (self.schema.resolve.resolve(document.file, include.value)) |found| break found;
                        }
                    } else @panic("Thrift_idl.Compat: schema was not validated");
                }
                const definition = for (target.definitions) |*d| {
                    if (std.mem.eql(u8, d.name.value, local)) break d;
                } else @panic("Thrift_idl.Compat: schema was not validated");
                switch (definition.kind) {
                    .typedef => |t| return self.expand(target, t),
                    .@"enum", .@"struct", .exception, .service => return .{ .reference = .{
                        .file = self.paths.get(target.file) orelse target.file,
                        .name = local,
                    } },
                }
            },
        }
    }
};

fn findField(fields: []const ast.Field, name: []const u8) ?*const ast.Field {
    for (fields) |*f| if (std.mem.eql(u8, f.name.value, name)) return f;
    return null;
}

fn findFieldById(fields: []const ast.Field, id: i16) ?*const ast.Field {
    for (fields) |*f| if (f.id.value == id) return f;
    return null;
}

const Checker = struct {
    arena: Allocator,
    old: Expander,
    new: Expander,
    changes: std.ArrayList(Change) = .empty,

    fn report(c: *Checker, at: ast.Location, context: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const detail = try std.fmt.allocPrint(c.arena, fmt, args);
        try c.changes.append(c.arena, .{ .at = at, .message = try std.fmt.allocPrint(c.arena, "{s}: {s}", .{ context, detail }) });
    }

    fn join(c: *Checker, a: []const u8, sep: []const u8, b: []const u8) Allocator.Error![]const u8 {
        return std.mem.concat(c.arena, u8, &.{ a, sep, b });
    }

    fn sameType(c: *Checker, old_doc: *const ast.Document, new_doc: *const ast.Document, left: ast.Type, right: ast.Type) Allocator.Error!bool {
        return Shape.same(try c.old.expand(old_doc, left), try c.new.expand(new_doc, right));
    }

    fn checkType(c: *Checker, old_doc: *const ast.Document, new_doc: *const ast.Document, context: []const u8, left: ast.Type, right: ast.Type) Allocator.Error!void {
        if (!try c.sameType(old_doc, new_doc, left, right)) try c.report(right.at, context, "type changed", .{});
    }

    fn checkFields(c: *Checker, old_doc: *const ast.Document, new_doc: *const ast.Document, context: []const u8, old_fields: []const ast.Field, new_fields: []const ast.Field) Allocator.Error!void {
        for (old_fields) |field| {
            const field_context = try c.join(context, ".", field.name.value);
            if (findField(new_fields, field.name.value)) |next| {
                if (field.id.value != next.id.value)
                    try c.report(next.id.at, field_context, "field ID renumbered from {d} to {d}", .{ field.id.value, next.id.value });
                try c.checkType(old_doc, new_doc, field_context, field.typ, next.typ);
                if (field.requiredness != .required and next.requiredness == .required)
                    try c.report(next.name.at, field_context, "field became required", .{});
            } else if (findFieldById(new_fields, field.id.value)) |next| {
                try c.report(next.id.at, field_context, "field ID {d} reused by {s}", .{ field.id.value, next.name.value });
            } else {
                try c.report(field.id.at, field_context, "field ID {d} removed", .{field.id.value});
            }
        }
        for (new_fields) |field| {
            if (field.requiredness != .optional and findField(old_fields, field.name.value) == null)
                try c.report(field.name.at, try c.join(context, ".", field.name.value), "new field must be optional", .{});
        }
    }

    fn checkMethods(c: *Checker, old_doc: *const ast.Document, new_doc: *const ast.Document, context: []const u8, old_methods: []const ast.Method, new_methods: []const ast.Method) Allocator.Error!void {
        for (old_methods) |method| {
            const method_context = try c.join(context, ".", method.name.value);
            const next = for (new_methods) |*m| {
                if (std.mem.eql(u8, m.name.value, method.name.value)) break m;
            } else {
                try c.report(method.name.at, method_context, "method removed", .{});
                continue;
            };
            const return_context = try c.join(method_context, "", " return");
            if (method.returns) |left| {
                if (next.returns) |right| {
                    try c.checkType(old_doc, new_doc, return_context, left, right);
                } else try c.report(next.name.at, return_context, "type changed", .{});
            } else if (next.returns != null) try c.report(next.name.at, return_context, "type changed", .{});
            try c.checkFields(old_doc, new_doc, try c.join(method_context, "", " arguments"), method.arguments, next.arguments);
            var same = method.throws.len == next.throws.len;
            if (same) for (method.throws) |field| {
                const other = findFieldById(next.throws, field.id.value) orelse {
                    same = false;
                    break;
                };
                if (!std.mem.eql(u8, field.name.value, other.name.value) or field.requiredness != other.requiredness or
                    !try c.sameType(old_doc, new_doc, field.typ, other.typ))
                {
                    same = false;
                    break;
                }
            };
            if (!same) try c.report(next.name.at, method_context, "throws changed", .{});
        }
    }

    fn compareDocument(c: *Checker, old_doc: *const ast.Document, new_doc: *const ast.Document) Allocator.Error!void {
        for (old_doc.definitions) |definition| {
            const context = definition.name.value;
            const next = for (new_doc.definitions) |*d| {
                if (std.mem.eql(u8, d.name.value, context)) break d;
            } else {
                try c.report(definition.name.at, context, "definition removed", .{});
                continue;
            };
            switch (definition.kind) {
                .typedef => |left| if (next.kind == .typedef) {
                    try c.checkType(old_doc, new_doc, context, left, next.kind.typedef);
                    continue;
                },
                .@"struct" => |left| if (next.kind == .@"struct") {
                    try c.checkFields(old_doc, new_doc, context, left, next.kind.@"struct");
                    continue;
                },
                .exception => |left| if (next.kind == .exception) {
                    try c.checkFields(old_doc, new_doc, context, left, next.kind.exception);
                    continue;
                },
                .service => |left| if (next.kind == .service) {
                    try c.checkMethods(old_doc, new_doc, context, left, next.kind.service);
                    continue;
                },
                .@"enum" => |left| if (next.kind == .@"enum") {
                    for (left) |m| {
                        const kept = for (next.kind.@"enum") |other| {
                            if (std.mem.eql(u8, m.name.value, other.name.value) and m.number.value == other.number.value) break true;
                        } else false;
                        if (!kept) try c.report(m.name.at, try c.join(context, ".", m.name.value), "enum value {d} removed or changed", .{m.number.value});
                    }
                    continue;
                },
            }
            try c.report(next.name.at, context, "definition kind changed", .{});
        }
    }
};

/// Report all breaking changes in the old API and new non-optional fields on
/// existing records and methods. Declaration order and source locations do
/// not affect the comparison. Typedefs are compared through their targets.
/// The result and its messages live in `arena`.
pub fn check(arena: Allocator, old: Schema, new: Schema) Allocator.Error![]const Change {
    var c: Checker = .{ .arena = arena, .old = try Expander.init(arena, old), .new = try Expander.init(arena, new) };
    var new_documents: std.StringHashMapUnmanaged(*const ast.Document) = .empty;
    for (new.documents) |entry| try new_documents.put(arena, entry.key, entry.document);
    for (old.documents) |entry| {
        if (new_documents.get(entry.key)) |next| {
            try c.compareDocument(entry.document, next);
        } else {
            try c.report(.{ .file = entry.document.file, .line = 1, .column = 1 }, entry.key, "IDL file removed", .{});
        }
    }
    return c.changes.items;
}

// PORT STATUS
// source: lib/thrift_idl/compat.ml (+ .mli)
// todos: 0    confidence: medium
// note: Option.get / List.find on an unvalidated schema → @panic (OCaml raised); no OCaml test, exercised by the idl-compat tool port
