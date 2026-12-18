//! Library-private: the one log source shared by the RPC server modules
//! (OCaml `Logs.Src.create "lns_rpc"`). Never log API keys, secrets or
//! payloads; identifiers only. OCaml `lib/lns_rpc/log.ml`.

const logger = @import("../../../lib/logger.zig");

pub const source = "lns_rpc";

pub fn debug(event: []const u8, message: []const u8) void {
    logger.debug(source, event, message, .{});
}

pub fn info(event: []const u8, message: []const u8) void {
    logger.info(source, event, message, .{});
}

pub fn warn(event: []const u8, message: []const u8) void {
    logger.warn(source, event, message, .{});
}

pub fn err(event: []const u8, message: []const u8) void {
    logger.err(source, event, message, .{});
}

// PORT STATUS
// source: lib/lns_rpc/log.ml
// todos: 0    confidence: high
// note: `Logs` source → `lib/logger.zig` scope "lns_rpc" (as lorawan_cli)
