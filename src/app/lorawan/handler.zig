const std = @import("std");

/// LoRaWAN placeholder handler used for UDP health checks
pub fn pingPong(listener: anytype, datagram: anytype) void {
    if (!std.mem.eql(u8, datagram.data, "ping")) return;
    listener.send(datagram.peer, "pong", null) catch {};
}

test "ping-pong handler compiles" {
    _ = pingPong;
}
