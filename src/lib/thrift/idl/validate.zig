//! Semantic checks for a parsed document and its reachable includes.
//!
//! The checker returns the first error it encounters, in the OCaml order:
//! documents are visited in byte order of their file identity (OCaml
//! `Map.Make (String)` bindings).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../../result.zig").Result;
const ast = @import("ast.zig");
const Diagnostic = @import("diagnostic.zig");
const filename = @import("../../compat/filename.zig");

const Fail = error{Diagnostic} || Allocator.Error;

/// `resolve ~from path` supplies an already parsed include relative to `from`.
pub const Resolver = struct {
    ctx: *const anyopaque,
    resolveFn: *const fn (ctx: *const anyopaque, from: []const u8, path: []const u8) ?*const ast.Document,

    pub fn resolve(r: Resolver, from: []const u8, path: []const u8) ?*const ast.Document {
        return r.resolveFn(r.ctx, from, path);
    }

    /// A resolver that never finds anything.
    pub const none: Resolver = .{ .ctx = undefined, .resolveFn = struct {
        fn f(_: *const anyopaque, _: []const u8, _: []const u8) ?*const ast.Document {
            return null;
        }
    }.f };
};

const Scope = struct {
    document: *const ast.Document,
    definitions: std.StringHashMapUnmanaged(*const ast.Definition),
    /// alias → file identity
    imports: std.StringHashMapUnmanaged([]const u8),
};

const Shape = enum { scalar, enumeration, record, error_record, container };
const AliasStatus = enum { visiting, checked };
const LocationMap = std.HashMapUnmanaged(ast.Location, AliasStatus, ast.Location.Context, 80);
const ShapeCache = std.HashMapUnmanaged(ast.Location, Shape, ast.Location.Context, 80);

const Checker = struct {
    arena: Allocator,
    resolver: Resolver,
    scopes: std.StringHashMapUnmanaged(*Scope) = .empty,
    statuses: LocationMap = .empty,
    cache: ShapeCache = .empty,
    failure: ?Diagnostic = null,

    fn fail(c: *Checker, at: ast.Location, comptime fmt: []const u8, args: anytype) Fail {
        c.failure = .{ .at = at, .kind = .{ .semantic = try std.fmt.allocPrint(c.arena, fmt, args) } };
        return error.Diagnostic;
    }

    /// OCaml `index ~kind`: the first duplicate name in list order fails.
    fn index(c: *Checker, comptime kind: []const u8, comptime T: type, list: []const T, nameOf: fn (*const T) ast.Located([]const u8)) Fail!std.StringHashMapUnmanaged(*const T) {
        var names: std.StringHashMapUnmanaged(*const T) = .empty;
        for (list) |*item| {
            const n = nameOf(item);
            const entry = try names.getOrPut(c.arena, n.value);
            if (entry.found_existing) return c.fail(n.at, "duplicate " ++ kind ++ " name '{s}'", .{n.value});
            entry.value_ptr.* = item;
        }
        return names;
    }

    const Visit = union(enum) {
        enter: struct { document: *const ast.Document, at: ast.Location },
        leave: []const u8,
    };

    fn build(c: *Checker, document: *const ast.Document, stack: *std.ArrayList(Visit), file: []const u8) Fail!*Scope {
        const definitions = try c.index("definition", ast.Definition, document.definitions, struct {
            fn f(d: *const ast.Definition) ast.Located([]const u8) {
                return d.name;
            }
        }.f);
        _ = try c.index("namespace scope", ast.Namespace, document.namespaces, struct {
            fn f(n: *const ast.Namespace) ast.Located([]const u8) {
                return n.scope;
            }
        }.f);
        var imports: std.StringHashMapUnmanaged([]const u8) = .empty;
        var children: std.ArrayList(Visit) = .empty;
        for (document.includes) |include| {
            const alias = filename.removeExtension(filename.basename(include.value));
            if (imports.contains(alias)) return c.fail(include.at, "duplicate include name '{s}'", .{alias});
            const included = c.resolver.resolve(document.file, include.value) orelse
                return c.fail(include.at, "cannot resolve include '{s}'", .{include.value});
            try imports.put(c.arena, alias, included.file);
            try children.append(c.arena, .{ .enter = .{ .document = included, .at = include.at } });
        }
        // pending = children @ (Leave file :: rest): the stack top is the front.
        try stack.append(c.arena, .{ .leave = file });
        var i = children.items.len;
        while (i > 0) {
            i -= 1;
            try stack.append(c.arena, children.items[i]);
        }
        const scope = try c.arena.create(Scope);
        scope.* = .{ .document = document, .definitions = definitions, .imports = imports };
        return scope;
    }

    fn collectScopes(c: *Checker, root: *const ast.Document) Fail!void {
        var active: std.StringHashMapUnmanaged(void) = .empty;
        var stack: std.ArrayList(Visit) = .empty;
        try stack.append(c.arena, .{ .enter = .{ .document = root, .at = .{ .file = root.file, .line = 1, .column = 1 } } });
        while (stack.pop()) |visit| switch (visit) {
            .leave => |file| _ = active.remove(file),
            .enter => |e| {
                const file = e.document.file;
                if (active.contains(file)) return c.fail(e.at, "cyclic include of '{s}'", .{file});
                if (c.scopes.contains(file)) continue;
                const scope = try c.build(e.document, &stack, file);
                try active.put(c.arena, file, {});
                try c.scopes.put(c.arena, file, scope);
            },
        };
    }

    const Found = struct { owner: *Scope, definition: *const ast.Definition };

    fn lookup(c: *Checker, scope: *Scope, at: ast.Location, name: []const u8) Fail!Found {
        var target: ?*Scope = scope;
        var local = name;
        if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
            local = name[dot + 1 ..];
            target = if (scope.imports.get(name[0..dot])) |file| c.scopes.get(file) else null;
        }
        const owner = target orelse return c.fail(at, "unknown type '{s}'", .{name});
        const definition = owner.definitions.get(local) orelse return c.fail(at, "unknown type '{s}'", .{name});
        if (definition.kind == .service) return c.fail(at, "service '{s}' cannot be used as a type", .{name});
        return .{ .owner = owner, .definition = definition };
    }

    const AliasStep = union(enum) {
        inspect: struct { scope: *Scope, typ: ast.Type },
        finish: ast.Location,
    };

    fn walk(c: *Checker, first: AliasStep) Fail!void {
        var stack: std.ArrayList(AliasStep) = .empty;
        try stack.append(c.arena, first);
        while (stack.pop()) |step| switch (step) {
            .finish => |at| try c.statuses.put(c.arena, at, .checked),
            .inspect => |inspect| switch (inspect.typ.value) {
                .base => {},
                .list, .set => |inner| try stack.append(c.arena, .{ .inspect = .{ .scope = inspect.scope, .typ = inner.* } }),
                .map => |m| {
                    try stack.append(c.arena, .{ .inspect = .{ .scope = inspect.scope, .typ = m.value.* } });
                    try stack.append(c.arena, .{ .inspect = .{ .scope = inspect.scope, .typ = m.key.* } });
                },
                .named => |name| {
                    const found = try c.lookup(inspect.scope, inspect.typ.at, name);
                    switch (found.definition.kind) {
                        .@"enum", .@"struct", .exception, .service => {},
                        .typedef => |target| {
                            const key = found.definition.name.at;
                            if (c.statuses.get(key)) |status| switch (status) {
                                .checked => {},
                                .visiting => return c.fail(inspect.typ.at, "cyclic typedef '{s}'", .{name}),
                            } else {
                                try c.statuses.put(c.arena, key, .visiting);
                                try stack.append(c.arena, .{ .finish = key });
                                try stack.append(c.arena, .{ .inspect = .{ .scope = found.owner, .typ = target } });
                            }
                        },
                    }
                },
            },
        };
    }

    fn checkAliases(c: *Checker, ordered: []const *Scope) Fail!void {
        for (ordered) |scope| for (scope.document.definitions) |def| switch (def.kind) {
            .typedef => try c.walk(.{ .inspect = .{ .scope = scope, .typ = .{ .at = def.name.at, .value = .{ .named = def.name.value } } } }),
            .@"enum", .@"struct", .exception, .service => {},
        };
    }

    fn classify(c: *Checker, start_scope: *Scope, start: ast.Type) Fail!Shape {
        var aliases: std.ArrayList(ast.Location) = .empty;
        var scope = start_scope;
        var typ = start;
        const result: Shape = while (true) switch (typ.value) {
            .base => break .scalar,
            .list, .set, .map => break .container,
            .named => |name| {
                const found = try c.lookup(scope, typ.at, name);
                switch (found.definition.kind) {
                    .typedef => |target| {
                        if (c.cache.get(found.definition.name.at)) |shape| break shape;
                        try aliases.append(c.arena, found.definition.name.at);
                        scope = found.owner;
                        typ = target;
                    },
                    .@"enum" => break .enumeration,
                    .@"struct" => break .record,
                    .exception => break .error_record,
                    .service => return c.fail(typ.at, "service '{s}' cannot be used as a type", .{name}),
                }
            },
        };
        for (aliases.items) |alias| try c.cache.put(c.arena, alias, result);
        return result;
    }

    fn checkType(c: *Checker, scope: *Scope, typ: ast.Type) Fail!void {
        switch (typ.value) {
            .base => {},
            .named => |name| _ = try c.lookup(scope, typ.at, name),
            .list, .set => |inner| try c.checkType(scope, inner.*),
            .map => |m| switch (try c.classify(scope, m.key.*)) {
                .scalar, .enumeration => try c.checkType(scope, m.value.*),
                .record, .error_record, .container => return c.fail(m.key.at, "map key must be a base type or enum", .{}),
            },
        }
    }

    fn checkFields(c: *Checker, scope: *Scope, throws: bool, fields: []const ast.Field) Fail!void {
        _ = try c.index("field", ast.Field, fields, struct {
            fn f(field: *const ast.Field) ast.Located([]const u8) {
                return field.name;
            }
        }.f);
        var ids: std.AutoHashMapUnmanaged(i16, void) = .empty;
        for (fields) |field| {
            const id = field.id.value;
            if (id <= 0) return c.fail(field.id.at, "field ID must be positive", .{});
            if (ids.contains(id)) return c.fail(field.id.at, "duplicate field ID {d}", .{id});
            if (throws) {
                switch (try c.classify(scope, field.typ)) {
                    .error_record => {},
                    .scalar, .enumeration, .record, .container => return c.fail(field.typ.at, "throws type must be an exception", .{}),
                }
            } else try c.checkType(scope, field.typ);
            try ids.put(c.arena, id, {});
        }
    }

    fn checkDefinition(c: *Checker, scope: *Scope, definition: *const ast.Definition) Fail!void {
        switch (definition.kind) {
            .typedef => |typ| try c.checkType(scope, typ),
            .@"enum" => |members| _ = try c.index("enum member", ast.EnumMember, members, struct {
                fn f(m: *const ast.EnumMember) ast.Located([]const u8) {
                    return m.name;
                }
            }.f),
            .@"struct", .exception => |members| try c.checkFields(scope, false, members),
            .service => |methods| {
                _ = try c.index("method", ast.Method, methods, struct {
                    fn f(m: *const ast.Method) ast.Located([]const u8) {
                        return m.name;
                    }
                }.f);
                for (methods) |meth| {
                    if (meth.returns) |returns| try c.checkType(scope, returns);
                    try c.checkFields(scope, false, meth.arguments);
                    try c.checkFields(scope, true, meth.throws);
                }
            },
        }
    }

    fn run(c: *Checker, root: *const ast.Document) Fail!void {
        try c.collectScopes(root);
        var ordered: std.ArrayList(*Scope) = .empty;
        var it = c.scopes.valueIterator();
        while (it.next()) |scope| try ordered.append(c.arena, scope.*);
        std.mem.sort(*Scope, ordered.items, {}, struct {
            fn lessThan(_: void, a: *Scope, b: *Scope) bool {
                return std.mem.lessThan(u8, a.document.file, b.document.file);
            }
        }.lessThan);
        try c.checkAliases(ordered.items);
        for (ordered.items) |scope| for (scope.document.definitions) |*def| try c.checkDefinition(scope, def);
    }
};

/// Each `Document.file` must be a stable, unique source identity across the
/// graph. References use the basename of a directly included path without
/// its extension. Include cycles and cyclic typedef expansions are rejected.
/// Working memory and diagnostic text are allocated from `arena`.
pub fn check(arena: Allocator, resolver: Resolver, root: *const ast.Document) Allocator.Error!Result(void, Diagnostic) {
    var checker: Checker = .{ .arena = arena, .resolver = resolver };
    checker.run(root) catch |e| switch (e) {
        error.Diagnostic => return .{ .err = checker.failure.? },
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .ok = {} };
}

// PORT STATUS
// source: lib/thrift_idl/validate.ml (+ .mli)
// todos: 0    confidence: medium
// note: Map/Set/Hashtbl → arena hash maps; Map iteration order reproduced by sorting files
