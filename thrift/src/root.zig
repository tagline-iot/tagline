//! Apache Thrift for Zig: the binary protocol, the framed transport on the
//! libuv loop, and the IDL front end that the code generator is built on.

/// The binary protocol and RPC dispatch. Generated code is bound to it with
/// `Define(wire, imports)`.
pub const wire = @import("wire.zig");
/// Framed connections, servers and clients over Unix sockets, TCP and TLS.
pub const transport = @import("transport.zig");
/// Parser, validation and compatibility checks for the IDL subset.
pub const idl = @import("idl.zig");
