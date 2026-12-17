//! Source-located syntax of the Tagline IDL subset.
//!
//! Lifetimes: identifiers and the file name borrow the parsed source and the
//! `file` argument (BORROW_PARAM); lists, nested types and decoded string
//! literals live in the parse arena (ARENA_REQUEST).

const std = @import("std");

/// Lines and byte columns are one-based.
pub const Location = struct {
    file: []const u8,
    line: u32,
    column: u32,

    pub fn eql(a: Location, b: Location) bool {
        return a.line == b.line and a.column == b.column and std.mem.eql(u8, a.file, b.file);
    }

    /// Hash-map context: OCaml `Hashtbl` keyed on a location.
    pub const Context = struct {
        pub fn hash(_: Context, key: Location) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(key.file);
            h.update(std.mem.asBytes(&key.line));
            h.update(std.mem.asBytes(&key.column));
            return h.final();
        }
        pub fn eql(_: Context, a: Location, b: Location) bool {
            return Location.eql(a, b);
        }
    };
};

pub fn Located(comptime T: type) type {
    return struct { value: T, at: Location };
}

pub const Base = enum { bool, byte, i16, i32, i64, double, string, binary };

pub const Type = Located(TypeDesc);

pub const TypeDesc = union(enum) {
    base: Base,
    named: []const u8,
    list: *const Type,
    set: *const Type,
    map: struct { key: *const Type, value: *const Type },
};

pub const Requiredness = enum { required, optional, default };

pub const Field = struct {
    id: Located(i16),
    requiredness: Requiredness,
    typ: Type,
    name: Located([]const u8),
};

pub const Method = struct {
    name: Located([]const u8),
    /// null for `void`.
    returns: ?Type,
    arguments: []const Field,
    throws: []const Field,
};

pub const EnumMember = struct { name: Located([]const u8), number: Located(i32) };

pub const Definition = struct {
    name: Located([]const u8),
    kind: Kind,

    pub const Kind = union(enum) {
        typedef: Type,
        @"enum": []const EnumMember,
        @"struct": []const Field,
        exception: []const Field,
        service: []const Method,
    };
};

pub const Namespace = struct { scope: Located([]const u8), target: Located([]const u8) };

/// OCaml `Ast.t`: one parsed IDL source.
pub const Document = struct {
    file: []const u8,
    namespaces: []const Namespace,
    includes: []const Located([]const u8),
    definitions: []const Definition,
};

// PORT STATUS
// source: lib/thrift_idl/ast.ml (+ .mli)
// todos: 0    confidence: high
// note: field IDs typed i16 (the parser rejects other values before building a Field)
