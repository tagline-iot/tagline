//! Apache Thrift: the binary protocol, RPC dispatch, and the IDL front end
//! that the code generator is built on. It does no networking: see the README
//! for how to connect it to a transport.

/// The binary protocol, framing, and RPC dispatch. Generated code is bound to
/// it with `Define(wire, imports)`.
pub const wire = @import("wire.zig");
/// Parser, validation and compatibility checks for the IDL subset.
pub const idl = @import("idl.zig");
