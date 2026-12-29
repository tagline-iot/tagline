//! Generates a contract module of the JavaScript SDK from Thrift IDL files:
//!
//!     generate-contract OUT.js FILE.thrift...
//!
//! The module exports what the SDK needs to know of the API:
//!
//!     services    { DeviceService: { getDevice: { args: ["dev_eui"], throws: ["NotFound"] } } }
//!     exceptions  { NotFound: ["resource", "id"] }
//!     enums       { Region: { UNKNOWN: 0, EU868: 1 } }
//!
//! `args` leaves out the request context, which the client adds. Types are
//! not checked here: the build of the server validates the same files.

const std = @import("std");
const idl = @import("thrift").idl;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return fail("usage: generate-contract OUT.js FILE.thrift...", .{});

    var definitions: std.StringArrayHashMapUnmanaged(idl.Ast.Definition) = .empty;
    for (args[2..]) |path| {
        const source = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(1024 * 1024));
        const document = switch (try idl.Parser.parse(arena, idl.Parser.default_limits, path, source)) {
            .ok => |document| document,
            .err => |diagnostic| return fail("{f}", .{diagnostic}),
        };
        for (document.definitions) |definition| {
            // One module holds all the files, so their names must differ.
            const entry = try definitions.getOrPut(arena, definition.name.value);
            if (entry.found_existing) return fail("{s}: '{s}' is defined in another file too", .{ path, definition.name.value });
            entry.value_ptr.* = definition;
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("// Generated from the Thrift IDL by sdk/js/tools/generate.zig. Do not edit.\n");
    try w.writeAll("\nexport const services = Object.freeze({\n");
    for (definitions.values()) |definition| switch (definition.kind) {
        .service => |methods| {
            try w.print("    {s}: Object.freeze({{\n", .{definition.name.value});
            for (methods) |method| {
                try w.print("        {s}: Object.freeze({{ args: [", .{method.name.value});
                var first = true;
                for (method.arguments) |argument| {
                    if (std.mem.eql(u8, argument.name.value, "ctx")) continue;
                    try item(w, &first, argument.name.value);
                }
                try w.writeAll("], throws: [");
                first = true;
                for (method.throws) |exception| try item(w, &first, localName(exception.typ.value.named));
                try w.writeAll("] }),\n");
            }
            try w.writeAll("    }),\n");
        },
        else => {},
    };
    try w.writeAll("});\n\nexport const exceptions = Object.freeze({\n");
    for (definitions.values()) |definition| switch (definition.kind) {
        .exception => |fields| {
            try w.print("    {s}: [", .{definition.name.value});
            var first = true;
            for (fields) |field| try item(w, &first, field.name.value);
            try w.writeAll("],\n");
        },
        else => {},
    };
    try w.writeAll("});\n\nexport const enums = Object.freeze({\n");
    for (definitions.values()) |definition| switch (definition.kind) {
        .@"enum" => |members| {
            try w.print("    {s}: Object.freeze({{ ", .{definition.name.value});
            for (members, 0..) |member, index| {
                if (index > 0) try w.writeAll(", ");
                try w.print("{s}: {d}", .{ member.name.value, member.number.value });
            }
            try w.writeAll(" }),\n");
        },
        else => {},
    };
    try w.writeAll("});\n");
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = out.written() });
    return 0;
}

fn item(w: *std.Io.Writer, first: *bool, name: []const u8) !void {
    if (!first.*) try w.writeAll(", ");
    first.* = false;
    try w.print("\"{s}\"", .{name});
}

/// `NotFound` for `common.NotFound`.
fn localName(name: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, name, '.')) |dot| name[dot + 1 ..] else name;
}

fn fail(comptime format: []const u8, args: anytype) u8 {
    std.debug.print("error: " ++ format ++ "\n", args);
    return 1;
}
