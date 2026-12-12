const std = @import("std");

/// CoAP message type, as defined by RFC 7252 section 3.
pub const Type = enum(u2) { confirmable = 0, non_confirmable = 1, acknowledgement = 2, reset = 3 };

/// CoAP option numbers commonly needed by an application connector. Unknown
/// options remain supported by the generic `Option` representation.
pub const option = struct {
    pub const observe: u16 = 6;
    pub const uri_path: u16 = 11;
    pub const content_format: u16 = 12;
    pub const max_age: u16 = 14;
    pub const uri_query: u16 = 15;
    pub const accept: u16 = 17;
    pub const block2: u16 = 23;
    pub const block1: u16 = 27;
    pub const size2: u16 = 28;
    pub const proxy_uri: u16 = 35;
    pub const proxy_scheme: u16 = 39;
    pub const size1: u16 = 60;
};

/// CoAP method and response codes in their compact wire representation.
pub const code = struct {
    pub const empty: u8 = 0;
    pub const get: u8 = 1;
    pub const post: u8 = 2;
    pub const put: u8 = 3;
    pub const delete: u8 = 4;
    pub const created: u8 = 65;
    pub const deleted: u8 = 66;
    pub const valid: u8 = 67;
    pub const changed: u8 = 68;
    pub const content: u8 = 69;
    pub const bad_request: u8 = 128;
    pub const not_found: u8 = 132;
    pub const method_not_allowed: u8 = 133;
    pub const service_unavailable: u8 = 163;
};

/// A wire-level CoAP option. `value` borrows the input to `parse` and is
/// borrowed by `encode`; the transport or connector owns the surrounding
/// storage. Options must be supplied in ascending number order.
pub const Option = struct {
    number: u16,
    value: []const u8,
};

pub const Message = struct {
    version: u2 = 1,
    msg_type: Type,
    code: u8,
    message_id: u16,
    token: []const u8 = &.{},
    options: []const Option = &.{},
    payload: []const u8 = &.{},
};

pub const ParseError = error{
    Truncated,
    InvalidVersion,
    InvalidTokenLength,
    InvalidOption,
    OptionsNotSorted,
    InvalidPayloadMarker,
    TooManyOptions,
};

pub const EncodeError = error{
    OutputTooSmall,
    InvalidVersion,
    InvalidTokenLength,
    OptionsNotSorted,
    InvalidOptionNumber,
    InvalidOptionLength,
};

pub const Header = struct {
    pub const size = 4;

    pub fn encodedSize(message: Message) EncodeError!usize {
        if (message.version != 1) return error.InvalidVersion;
        if (message.token.len > 8) return error.InvalidTokenLength;

        var total: usize = Header.size + message.token.len;
        var previous: u16 = 0;
        for (message.options) |opt| {
            if (opt.number < previous) return error.OptionsNotSorted;
            if (opt.value.len > 65804) return error.InvalidOptionLength;
            const delta = opt.number - previous;
            total += fieldSize(delta, opt.value.len);
            previous = opt.number;
        }
        if (message.payload.len != 0) total += 1 + message.payload.len;
        return total;
    }
};

pub fn encodedSize(message: Message) EncodeError!usize {
    return Header.encodedSize(message);
}

/// Encodes one complete datagram into `out`.
pub fn encode(message: Message, out: []u8) EncodeError![]u8 {
    const needed = try encodedSize(message);
    if (out.len < needed) return error.OutputTooSmall;

    out[0] = (@as(u8, message.version) << 6) |
        (@as(u8, @backingInt(message.msg_type)) << 4) |
        @as(u8, @intCast(message.token.len));
    out[1] = message.code;
    std.mem.writeInt(u16, out[2..4], message.message_id, .big);
    var at: usize = 4;
    @memcpy(out[at .. at + message.token.len], message.token);
    at += message.token.len;

    var previous: u16 = 0;
    for (message.options) |opt| {
        at += encodeField(out[at..], opt.number - previous, opt.value.len, opt.value);
        previous = opt.number;
    }
    if (message.payload.len != 0) {
        out[at] = 0xff;
        at += 1;
        @memcpy(out[at .. at + message.payload.len], message.payload);
        at += message.payload.len;
    }
    return out[0..at];
}

/// Parses a complete CoAP datagram. Option and value slices borrow `raw`.
pub fn parse(raw: []const u8, options_out: []Option) ParseError!Message {
    if (raw.len < Header.size) return error.Truncated;
    const first = raw[0];
    const version: u2 = @intCast(first >> 6);
    if (version != 1) return error.InvalidVersion;
    const token_len: usize = first & 0x0f;
    if (token_len > 8) return error.InvalidTokenLength;
    if (raw.len < Header.size + token_len) return error.Truncated;

    var message = Message{
        .version = version,
        .msg_type = @fromBackingInt(@intCast((first >> 4) & 3)),
        .code = raw[1],
        .message_id = std.mem.readInt(u16, raw[2..4], .big),
        .token = raw[4 .. 4 + token_len],
    };
    var at: usize = 4 + token_len;
    var number: u16 = 0;
    var count: usize = 0;
    while (at < raw.len) {
        if (raw[at] == 0xff) {
            at += 1;
            if (at == raw.len) return error.InvalidPayloadMarker;
            message.options = options_out[0..count];
            message.payload = raw[at..];
            return message;
        }
        const byte = raw[at];
        at += 1;
        const delta = try readExtended(byte >> 4, raw, &at);
        const length = try readExtended(byte & 0x0f, raw, &at);
        if (delta > std.math.maxInt(u16) - number) return error.InvalidOption;
        number += @intCast(delta);
        if (count >= options_out.len) return error.TooManyOptions;
        if (raw.len - at < length) return error.Truncated;
        options_out[count] = .{ .number = number, .value = raw[at .. at + length] };
        count += 1;
        at += length;
    }
    message.options = options_out[0..count];
    return message;
}

fn fieldSize(delta: u16, length: usize) usize {
    return 1 + extendedSize(delta) + extendedSize(length);
}

fn extendedSize(value: anytype) usize {
    if (value < 13) return 0;
    if (value < 269) return 1;
    return 2;
}

fn encodeField(out: []u8, delta: u16, length: usize, value: []const u8) usize {
    const delta_size = extendedSize(delta);
    const length_size = extendedSize(length);
    out[0] = (@as(u8, @intCast(nibble(delta))) << 4) | @as(u8, @intCast(nibble(length)));
    var at: usize = 1;
    at += writeExtended(out[at..], delta, delta_size);
    at += writeExtended(out[at..], length, length_size);
    @memcpy(out[at .. at + value.len], value);
    return at + value.len;
}

fn nibble(value: anytype) u8 {
    if (value < 13) return @intCast(value);
    if (value < 269) return 13;
    return 14;
}

fn writeExtended(out: []u8, value: anytype, width: usize) usize {
    if (width == 0) return 0;
    if (width == 1) {
        out[0] = @intCast(value - 13);
        return 1;
    }
    std.mem.writeInt(u16, out[0..2], @intCast(value - 269), .big);
    return 2;
}

fn readExtended(nibble_value: u8, raw: []const u8, at: *usize) ParseError!usize {
    return switch (nibble_value) {
        0...12 => nibble_value,
        13 => blk: {
            if (raw.len -| at.* < 1) return error.Truncated;
            const value = raw[at.*] + 13;
            at.* += 1;
            break :blk value;
        },
        14 => blk: {
            if (raw.len -| at.* < 2) return error.Truncated;
            const value = (@as(u16, raw[at.*]) << 8) | raw[at.* + 1];
            at.* += 2;
            break :blk @as(usize, value) + 269;
        },
        else => error.InvalidOption,
    };
}

test "CoAP round trip preserves token, options, and payload" {
    const input = Message{
        .msg_type = .confirmable,
        .code = 2, // POST
        .message_id = 0x1234,
        .token = "ab",
        .options = &.{ .{ .number = 11, .value = "telemetry" }, .{ .number = 12, .value = "application/cbor" } },
        .payload = "hello",
    };
    var wire: [128]u8 = undefined;
    const encoded = try encode(input, &wire);
    var parsed_options: [4]Option = undefined;
    const output = try parse(encoded, &parsed_options);
    try std.testing.expectEqual(Type.confirmable, output.msg_type);
    try std.testing.expectEqual(@as(u16, 0x1234), output.message_id);
    try std.testing.expectEqualStrings("ab", output.token);
    try std.testing.expectEqualStrings("telemetry", output.options[0].value);
    try std.testing.expectEqualStrings("application/cbor", output.options[1].value);
    try std.testing.expectEqualStrings("hello", output.payload);
}

test "CoAP rejects malformed payload marker and unsupported option nibble" {
    var options: [1]Option = undefined;
    try std.testing.expectError(error.InvalidPayloadMarker, parse(&.{ 0x40, 0, 0, 1, 0xff }, &options));
    try std.testing.expectError(error.InvalidOption, parse(&.{ 0x40, 0, 0, 1, 0xf0 }, &options));
}
