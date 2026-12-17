//! Zig stubs of the reconciler admin API, generated at build time by
//! `thrift_gen zig` from the vendored contract
//! (vendor/tagline-idl/tagline/admin/v1/orchestrator.thrift, D7).
//!
//! Port of the `admin_idl` library (lib/admin_idl/dune).

const wire = @import("../../lib/thrift/wire.zig");

pub const orchestrator = @import("admin_idl_orchestrator").Define(wire, .{});

test "admin idl generates and type-checks" {
    @import("std").testing.refAllDecls(orchestrator);
}

// PORT STATUS
// source: lib/admin_idl/dune (generated orchestrator.ml)
// status: complete
