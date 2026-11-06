/// MQTT application callback. Protocol parsing and responses belong here;
/// the TCP transport only owns connections and forwards borrowed data.
pub fn handle(connection: anytype, status: i64, data: []const u8) void {
    _ = status;
    _ = data;
    // MQTT handling will be added here. Keep the connection open while the
    // application protocol is being implemented.
    _ = connection;
}

test "MQTT handler compiles" {
    _ = handle;
}
