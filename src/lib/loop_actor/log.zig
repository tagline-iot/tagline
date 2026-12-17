//! Port of lib/eio_actor/log.ml: the one log scope shared by the runtime
//! (`Logs` source "eio_actor" → logger scope "loop_actor"). Payloads are never
//! logged; callers pass ids, generations and error names only.

const logger = @import("../logger.zig");

pub const scope = "loop_actor";

pub fn debug(event: []const u8, fields: anytype) void {
    logger.debug(scope, event, event, fields);
}
pub fn info(event: []const u8, fields: anytype) void {
    logger.info(scope, event, event, fields);
}
pub fn warn(event: []const u8, fields: anytype) void {
    logger.warn(scope, event, event, fields);
}
pub fn err(event: []const u8, fields: anytype) void {
    logger.err(scope, event, event, fields);
}

// PORT STATUS
// source: lib/eio_actor/log.ml
// status: complete
// deviations: Logs source → logger scope; messages are event names plus
//   structured fields instead of format strings.
