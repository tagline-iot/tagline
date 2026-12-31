//! The generated `tagline.v1` traffic contract
//! (`idl/tagline/v1/traffic.thrift`), built by `thrift_gen`
//! at build time and bound here to the Zig thrift wire.

pub const Traffic = @import("lns_v1_traffic").Define(@import("thrift").wire, .{ .common = @import("common.zig").Common, .payloads = @import("payloads.zig").Payloads });
