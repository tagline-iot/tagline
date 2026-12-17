//! Read-time application payload decoding (ADR-0007 §9).
//!
//! Port of lib/lns_domain/payload_decode.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const wiretype = @import("../../../lib/wiretype.zig");
const PayloadSchemaRef = @import("payload_schema_ref.zig");
const Decoded = wiretype.Interp.Decoded;
const DecodeError = wiretype.DecodeError;

pub const PayloadDecode = union(enum) {
    decoded: struct { schema_ref: PayloadSchemaRef, value: Decoded },
    no_schema,
    failed: struct { schema_ref: PayloadSchemaRef, err: DecodeError },

    /// With a pinned reference, preserves the decoded result or interpreter
    /// error. With no reference, returns `.no_schema`.
    pub fn ofResult(schema_ref: ?PayloadSchemaRef, result: wiretype.Result(Decoded, DecodeError)) PayloadDecode {
        const pinned = schema_ref orelse return .no_schema;
        return switch (result) {
            .ok => |value| .{ .decoded = .{ .schema_ref = pinned, .value = value } },
            .err => |err| .{ .failed = .{ .schema_ref = pinned, .err = err } },
        };
    }

    /// Decodes only on ports 1 through 223 and only when both a reference and
    /// descriptor are supplied. Otherwise returns `.no_schema`. The caller
    /// supplies the descriptor for the pinned reference and handles descriptor
    /// load errors before calling this function. The decoded value lives in
    /// `arena`.
    pub fn decodeApplication(arena: Allocator, schema_ref: ?PayloadSchemaRef, schema: ?*const wiretype.Schema, fport: i64, payload: []const u8) Allocator.Error!PayloadDecode {
        if (fport < 1 or fport > 223) return .no_schema;
        if (schema_ref == null) return .no_schema;
        const descriptor = schema orelse return .no_schema;
        return ofResult(schema_ref, try wiretype.Interp.decode(arena, descriptor, payload));
    }
};

// PORT STATUS
// source: lib/lns_domain/payload_decode.ml (+ .mli)
// status: complete
// divergences: `t` → `PayloadDecode`; decoding takes an arena.
