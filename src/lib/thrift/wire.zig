//! Pure Apache Thrift Binary protocol and framed transport codec.
//!
//! Wire layouts and IDs: Apache Thrift doc/specs/thrift-binary-protocol.md
//! and doc/specs/thrift-rpc.md.
//!
//! Port conventions (docs/lns-port/PORTING.md §6–7):
//! - Reads return `DecodeError!T`; on `error.Decode` the typed OCaml error is
//!   in `Reader.failure`. Discard the reader after an error, as in the OCaml.
//! - Strings read from a `Reader` borrow its input (BORROW_PARAM). `Value`
//!   containers are allocated from a caller arena and are never freed
//!   individually (ARENA_REQUEST).
//! - Writers append to a `compat.Buffer` and fail only with OutOfMemory.
//!   Byte, i16 and field-ID writers take `i8`/`i16`, so the OCaml
//!   `Invalid_argument` range checks are enforced by the types.

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Result = @import("../result.zig").Result;
pub const Buffer = @import("../compat/buffer.zig");

pub const WireType = enum {
    bool,
    byte,
    i16,
    i32,
    i64,
    double,
    string,
    @"struct",
    map,
    set,
    list,

    pub fn id(self: WireType) u8 {
        return switch (self) {
            .bool => 2,
            .byte => 3,
            .double => 4,
            .i16 => 6,
            .i32 => 8,
            .i64 => 10,
            .string => 11,
            .@"struct" => 12,
            .map => 13,
            .set => 14,
            .list => 15,
        };
    }

    pub fn ofId(value: u8) ?WireType {
        return switch (value) {
            2 => .bool,
            3 => .byte,
            4 => .double,
            6 => .i16,
            8 => .i32,
            10 => .i64,
            11 => .string,
            12 => .@"struct",
            13 => .map,
            14 => .set,
            15 => .list,
            else => null,
        };
    }
};

/// The untyped value AST. `byte`, `i16` and struct field IDs hold OCaml
/// `int`s so that `writeValue` can report `invalid_integer` as the OCaml did.
pub const Value = union(enum) {
    bool: bool,
    byte: i64,
    i16: i64,
    i32: i32,
    i64: i64,
    double: f64,
    string: []const u8,
    @"struct": []const Field,
    map: struct { key: WireType, value: WireType, pairs: []const Pair },
    set: Items,
    list: Items,

    pub const Items = struct { element: WireType, items: []const Value };
    pub const Field = struct { id: i64, value: Value };
    pub const Pair = struct { key: Value, value: Value };

    pub fn wireType(self: Value) WireType {
        return switch (self) {
            .bool => .bool,
            .byte => .byte,
            .i16 => .i16,
            .i32 => .i32,
            .i64 => .i64,
            .double => .double,
            .string => .string,
            .@"struct" => .@"struct",
            .map => .map,
            .set => .set,
            .list => .list,
        };
    }
};

pub const typeOfValue = Value.wireType;

pub const Limit = enum { frame, string_length, collection_length, depth };

pub const Error = union(enum) {
    truncated: struct { offset: usize, needed: usize, remaining: usize },
    limit_exceeded: struct { limit: Limit, maximum: usize, actual: usize },
    negative_length: i32,
    unknown_type: u8,
    invalid_bool: u8,
    non_strict_message,
    unsupported_version: i32,
    unknown_message_type: u8,
    invalid_integer: i64,
    /// Field ID in a generated record decoder.
    missing_required_field: i16,
    type_mismatch: struct { expected: WireType, actual: WireType },
};

pub const DecodeError = error{Decode};
pub const ReadError = DecodeError || Allocator.Error;

pub const Limits = struct {
    max_frame: usize,
    max_string: usize,
    max_collection: usize,
    max_depth: usize,
};

/// Fails with `error.InvalidArgument` (OCaml `Invalid_argument`) for a frame
/// bound outside [1..16_384_000], a string bound above the frame bound, or a
/// depth above 256. The depth cap bounds recursive decoding even with
/// caller-supplied limits.
pub fn limits(max_frame: usize, max_string: usize, max_collection: usize, max_depth: usize) error{InvalidArgument}!Limits {
    if (max_frame < 1 or max_frame > 16_384_000 or max_string > max_frame or max_depth > 256)
        return error.InvalidArgument;
    return .{ .max_frame = max_frame, .max_string = max_string, .max_collection = max_collection, .max_depth = max_depth };
}

/// 1 MiB for frames and strings, 10,000 items per collection, and a depth of 32.
pub const default_limits: Limits = .{ .max_frame = 1_048_576, .max_string = 1_048_576, .max_collection = 10_000, .max_depth = 32 };

fn checkLimit(limit: Limit, maximum: usize, actual: usize) ?Error {
    if (actual > maximum) return .{ .limit_exceeded = .{ .limit = limit, .maximum = maximum, .actual = actual } };
    return null;
}

fn checkedLength(limit: Limit, maximum: usize, raw: i32) Result(usize, Error) {
    if (raw < 0) return .{ .err = .{ .negative_length = raw } };
    const actual: usize = @intCast(raw);
    if (checkLimit(limit, maximum, actual)) |e| return .{ .err = e };
    return .{ .ok = actual };
}

pub const FieldHeader = union(enum) {
    stop,
    field: struct { id: i16, ty: WireType },
};

pub const ListHeader = struct { element: WireType, count: usize };
pub const MapHeader = struct { key: WireType, value: WireType, count: usize };

/// A cursor over one input. Reads consume the cursor as they progress. A
/// reader belongs to one sequential decoding operation.
pub const Reader = struct {
    input: []const u8,
    limits: Limits,
    cursor: usize = 0,
    depth: usize = 0,
    /// Set when a read returns `error.Decode`.
    failure: ?Error = null,

    /// Checks the entire input against the frame bound.
    pub fn init(lim: Limits, input: []const u8) Result(Reader, Error) {
        if (checkLimit(.frame, lim.max_frame, input.len)) |e| return .{ .err = e };
        return .{ .ok = .{ .input = input, .limits = lim } };
    }

    pub fn position(r: *const Reader) usize {
        return r.cursor;
    }

    pub fn remaining(r: *const Reader) usize {
        return r.input.len - r.cursor;
    }

    pub fn fail(r: *Reader, e: Error) DecodeError {
        r.failure = e;
        return error.Decode;
    }

    fn take(r: *Reader, needed: usize) DecodeError!usize {
        const offset = r.cursor;
        const rest = r.remaining();
        if (needed > rest) return r.fail(.{ .truncated = .{ .offset = offset, .needed = needed, .remaining = rest } });
        r.cursor = offset + needed;
        return offset;
    }

    fn readInt(r: *Reader, comptime T: type) DecodeError!T {
        const n = @divExact(@bitSizeOf(T), 8);
        const offset = try r.take(n);
        return std.mem.readInt(T, r.input[offset..][0..n], .big);
    }

    fn readUint8(r: *Reader) DecodeError!u8 {
        return r.readInt(u8);
    }

    pub fn readByte(r: *Reader) DecodeError!i8 {
        return r.readInt(i8);
    }

    pub fn readI16(r: *Reader) DecodeError!i16 {
        return r.readInt(i16);
    }

    pub fn readI32(r: *Reader) DecodeError!i32 {
        return r.readInt(i32);
    }

    pub fn readI64(r: *Reader) DecodeError!i64 {
        return r.readInt(i64);
    }

    pub fn readDouble(r: *Reader) DecodeError!f64 {
        return @bitCast(try r.readI64());
    }

    pub fn readBool(r: *Reader) DecodeError!bool {
        return switch (try r.readUint8()) {
            0 => false,
            1 => true,
            else => |n| r.fail(.{ .invalid_bool = n }),
        };
    }

    fn readLength(r: *Reader, limit: Limit, maximum: usize) DecodeError!usize {
        return switch (checkedLength(limit, maximum, try r.readI32())) {
            .ok => |n| n,
            .err => |e| r.fail(e),
        };
    }

    fn readStringLength(r: *Reader) DecodeError!usize {
        return r.readLength(.string_length, r.limits.max_string);
    }

    /// Borrows the reader's input.
    pub fn readString(r: *Reader) DecodeError![]const u8 {
        const len = try r.readStringLength();
        const offset = try r.take(len);
        return r.input[offset..][0..len];
    }

    fn readType(r: *Reader) DecodeError!WireType {
        const tag = try r.readUint8();
        return WireType.ofId(tag) orelse r.fail(.{ .unknown_type = tag });
    }

    pub fn readFieldHeader(r: *Reader) DecodeError!FieldHeader {
        const tag = try r.readUint8();
        if (tag == 0) return .stop;
        const ty = WireType.ofId(tag) orelse return r.fail(.{ .unknown_type = tag });
        const field_id = try r.readI16();
        return .{ .field = .{ .id = field_id, .ty = ty } };
    }

    fn readCount(r: *Reader) DecodeError!usize {
        return r.readLength(.collection_length, r.limits.max_collection);
    }

    pub fn readListHeader(r: *Reader) DecodeError!ListHeader {
        const element = try r.readType();
        return .{ .element = element, .count = try r.readCount() };
    }

    pub const readSetHeader = readListHeader;

    pub fn readMapHeader(r: *Reader) DecodeError!MapHeader {
        const key = try r.readType();
        const value = try r.readType();
        return .{ .key = key, .value = value, .count = try r.readCount() };
    }

    /// `with_container`, split in two: call `try r.enter(); defer r.leave();`
    /// once per struct, map, set or list, around its header and contents. An
    /// empty container counts as one level.
    pub fn enter(r: *Reader) DecodeError!void {
        const depth = r.depth + 1;
        if (checkLimit(.depth, r.limits.max_depth, depth)) |e| return r.fail(e);
        r.depth = depth;
    }

    pub fn leave(r: *Reader) void {
        r.depth -= 1;
    }

    /// Reads a value including its container headers, checking nesting
    /// internally. Containers are allocated from `arena`.
    pub fn readValue(r: *Reader, arena: Allocator, ty: WireType) ReadError!Value {
        switch (ty) {
            .bool => return .{ .bool = try r.readBool() },
            .byte => return .{ .byte = try r.readByte() },
            .i16 => return .{ .i16 = try r.readI16() },
            .i32 => return .{ .i32 = try r.readI32() },
            .i64 => return .{ .i64 = try r.readI64() },
            .double => return .{ .double = try r.readDouble() },
            .string => return .{ .string = try r.readString() },
            .@"struct" => {
                try r.enter();
                defer r.leave();
                var fields: std.ArrayList(Value.Field) = .empty;
                while (true) switch (try r.readFieldHeader()) {
                    .stop => break,
                    .field => |f| {
                        const value = try r.readValue(arena, f.ty);
                        try fields.append(arena, .{ .id = f.id, .value = value });
                    },
                };
                return .{ .@"struct" = fields.items };
            },
            .list, .set => {
                try r.enter();
                defer r.leave();
                const header = try r.readListHeader();
                var items: std.ArrayList(Value) = .empty;
                for (0..header.count) |_| try items.append(arena, try r.readValue(arena, header.element));
                return if (ty == .list)
                    .{ .list = .{ .element = header.element, .items = items.items } }
                else
                    .{ .set = .{ .element = header.element, .items = items.items } };
            },
            .map => {
                try r.enter();
                defer r.leave();
                const header = try r.readMapHeader();
                var pairs: std.ArrayList(Value.Pair) = .empty;
                for (0..header.count) |_| {
                    const k = try r.readValue(arena, header.key);
                    const v = try r.readValue(arena, header.value);
                    try pairs.append(arena, .{ .key = k, .value = v });
                }
                return .{ .map = .{ .key = header.key, .value = header.value, .pairs = pairs.items } };
            },
        }
    }

    fn discard(r: *Reader, len: usize) DecodeError!void {
        _ = try r.take(len);
    }

    /// Advances over one value without building an AST or copying string contents.
    pub fn skip(r: *Reader, ty: WireType) DecodeError!void {
        switch (ty) {
            .bool => _ = try r.readBool(),
            .byte => try r.discard(1),
            .i16 => try r.discard(2),
            .i32 => try r.discard(4),
            .i64, .double => try r.discard(8),
            .string => try r.discard(try r.readStringLength()),
            .@"struct" => {
                try r.enter();
                defer r.leave();
                while (true) switch (try r.readFieldHeader()) {
                    .stop => break,
                    .field => |f| try r.skip(f.ty),
                };
            },
            .list, .set => {
                try r.enter();
                defer r.leave();
                const header = try r.readListHeader();
                for (0..header.count) |_| try r.skip(header.element);
            },
            .map => {
                try r.enter();
                defer r.leave();
                const header = try r.readMapHeader();
                for (0..header.count) |_| {
                    try r.skip(header.key);
                    try r.skip(header.value);
                }
            },
        }
    }
};

/// `reader ~limits input`.
pub const reader = Reader.init;

// ---------------------------------------------------------------- writers

pub fn writeBool(b: *Buffer, value: bool) Allocator.Error!void {
    try b.addByte(@intFromBool(value));
}

pub fn writeByte(b: *Buffer, value: i8) Allocator.Error!void {
    try b.addByte(@bitCast(value));
}

pub fn writeI16(b: *Buffer, value: i16) Allocator.Error!void {
    try b.addInt(i16, value, .big);
}

pub fn writeI32(b: *Buffer, value: i32) Allocator.Error!void {
    try b.addInt(i32, value, .big);
}

pub fn writeI64(b: *Buffer, value: i64) Allocator.Error!void {
    try b.addInt(i64, value, .big);
}

pub fn writeDouble(b: *Buffer, value: f64) Allocator.Error!void {
    try writeI64(b, @bitCast(value));
}

/// Lengths must fit a nonnegative signed i32 (OCaml: `Invalid_argument`).
fn writeLength(b: *Buffer, len: usize) Allocator.Error!void {
    if (len > 0x7fff_ffff) @panic("Thrift_wire: length outside i32");
    try writeI32(b, @intCast(len));
}

pub fn writeString(b: *Buffer, value: []const u8) Allocator.Error!void {
    try writeLength(b, value.len);
    try b.addSlice(value);
}

fn writeType(b: *Buffer, ty: WireType) Allocator.Error!void {
    try b.addByte(ty.id());
}

pub fn writeFieldHeader(b: *Buffer, header: FieldHeader) Allocator.Error!void {
    switch (header) {
        .stop => try b.addByte(0),
        .field => |f| {
            try writeType(b, f.ty);
            try writeI16(b, f.id);
        },
    }
}

pub fn writeListHeader(b: *Buffer, element: WireType, count: usize) Allocator.Error!void {
    if (count > 0x7fff_ffff) @panic("Thrift_wire: length outside i32");
    try writeType(b, element);
    try writeLength(b, count);
}

pub const writeSetHeader = writeListHeader;

pub fn writeMapHeader(b: *Buffer, key: WireType, value: WireType, count: usize) Allocator.Error!void {
    if (count > 0x7fff_ffff) @panic("Thrift_wire: length outside i32");
    try writeType(b, key);
    try writeType(b, value);
    try writeLength(b, count);
}

const WriteFailure = error{Encode} || Allocator.Error;

fn checkedInt(failure: *?Error, minimum: i64, maximum: i64, n: i64) error{Encode}!void {
    if (n < minimum or n > maximum) {
        failure.* = .{ .invalid_integer = n };
        return error.Encode;
    }
}

fn writeValueInner(b: *Buffer, failure: *?Error, value: Value) WriteFailure!void {
    switch (value) {
        .bool => |n| try writeBool(b, n),
        .byte => |n| {
            try checkedInt(failure, -128, 127, n);
            try writeByte(b, @intCast(n));
        },
        .i16 => |n| {
            try checkedInt(failure, -32_768, 32_767, n);
            try writeI16(b, @intCast(n));
        },
        .i32 => |n| try writeI32(b, n),
        .i64 => |n| try writeI64(b, n),
        .double => |n| try writeDouble(b, n),
        .string => |s| {
            try checkedInt(failure, 0, 0x7fff_ffff, @intCast(s.len));
            try writeString(b, s);
        },
        .@"struct" => |fields| {
            for (fields) |f| {
                try checkedInt(failure, -32_768, 32_767, f.id);
                try writeFieldHeader(b, .{ .field = .{ .id = @intCast(f.id), .ty = f.value.wireType() } });
                try writeValueInner(b, failure, f.value);
            }
            try writeFieldHeader(b, .stop);
        },
        .list, .set => |c| {
            try checkedInt(failure, 0, 0x7fff_ffff, @intCast(c.items.len));
            try writeListHeader(b, c.element, c.items.len);
            for (c.items) |item| try writeAs(b, failure, c.element, item);
        },
        .map => |m| {
            try checkedInt(failure, 0, 0x7fff_ffff, @intCast(m.pairs.len));
            try writeMapHeader(b, m.key, m.value, m.pairs.len);
            for (m.pairs) |p| {
                try writeAs(b, failure, m.key, p.key);
                try writeAs(b, failure, m.value, p.value);
            }
        },
    }
}

fn writeAs(b: *Buffer, failure: *?Error, expected: WireType, value: Value) WriteFailure!void {
    const actual = value.wireType();
    if (expected != actual) {
        failure.* = .{ .type_mismatch = .{ .expected = expected, .actual = actual } };
        return error.Encode;
    }
    try writeValueInner(b, failure, value);
}

/// Appends one value, retaining the original buffer contents on a typed
/// error. Collection members must match their declared wire types.
pub fn writeValue(b: *Buffer, value: Value) Allocator.Error!Result(void, Error) {
    const start = b.length();
    errdefer b.truncate(start);
    var failure: ?Error = null;
    writeValueInner(b, &failure, value) catch |e| switch (e) {
        error.Encode => {
            b.truncate(start);
            return .{ .err = failure.? };
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .ok = {} };
}

// ---------------------------------------------------------------- messages

pub const MessageType = enum(u8) { call = 1, reply = 2, exception = 3, oneway = 4 };

pub const MessageHeader = struct {
    /// Raw bytes, including any multiplexed service prefix. Borrowed.
    name: []const u8,
    message_type: MessageType,
    seqid: i32,
};

const version: u32 = 0x8001_0000;

pub fn readMessageHeader(r: *Reader) DecodeError!MessageHeader {
    const tag = try r.readI32();
    const wire_version: u32 = @as(u32, @bitCast(tag)) & 0xffff_0000;
    if (tag >= 0) return r.fail(.non_strict_message);
    if (wire_version != version) return r.fail(.{ .unsupported_version = @bitCast(wire_version) });
    const type_id: u8 = @truncate(@as(u32, @bitCast(tag)));
    const message_type: MessageType = switch (type_id) {
        1...4 => @fromBackingInt(@intCast(type_id)),
        else => return r.fail(.{ .unknown_message_type = type_id }),
    };
    const name = try r.readString();
    const seqid = try r.readI32();
    return .{ .name = name, .message_type = message_type, .seqid = seqid };
}

pub fn writeMessageHeader(b: *Buffer, header: MessageHeader) Allocator.Error!void {
    try writeI32(b, @bitCast(version | @backingInt(header.message_type)));
    try writeString(b, header.name);
    try writeI32(b, header.seqid);
}

pub const ApplicationException = struct {
    message: ?[]const u8,
    code: Code,

    pub const Code = union(enum) {
        unknown,
        unknown_method,
        invalid_message_type,
        wrong_method_name,
        bad_sequence_id,
        missing_result,
        internal_error,
        protocol_error,
        invalid_transform,
        invalid_protocol,
        unsupported_client_type,
        other: i32,

        pub fn ofI32(n: i32) Code {
            return switch (n) {
                0 => .unknown,
                1 => .unknown_method,
                2 => .invalid_message_type,
                3 => .wrong_method_name,
                4 => .bad_sequence_id,
                5 => .missing_result,
                6 => .internal_error,
                7 => .protocol_error,
                8 => .invalid_transform,
                9 => .invalid_protocol,
                10 => .unsupported_client_type,
                else => .{ .other = n },
            };
        }

        pub fn toI32(code: Code) i32 {
            return switch (code) {
                .unknown => 0,
                .unknown_method => 1,
                .invalid_message_type => 2,
                .wrong_method_name => 3,
                .bad_sequence_id => 4,
                .missing_result => 5,
                .internal_error => 6,
                .protocol_error => 7,
                .invalid_transform => 8,
                .invalid_protocol => 9,
                .unsupported_client_type => 10,
                .other => |n| n,
            };
        }
    };

    /// An absent message is null and an absent code defaults to `unknown`.
    /// Unknown fields and fields with mismatched types are skipped. The
    /// message borrows the reader's input.
    pub fn read(r: *Reader) DecodeError!ApplicationException {
        try r.enter();
        defer r.leave();
        var result: ApplicationException = .{ .message = null, .code = .unknown };
        while (true) switch (try r.readFieldHeader()) {
            .stop => return result,
            .field => |f| {
                if (f.id == 1 and f.ty == .string) {
                    result.message = try r.readString();
                } else if (f.id == 2 and f.ty == .i32) {
                    result.code = Code.ofI32(try r.readI32());
                } else try r.skip(f.ty);
            },
        };
    }

    pub fn write(b: *Buffer, value: ApplicationException) Allocator.Error!void {
        if (value.message) |text| {
            try writeFieldHeader(b, .{ .field = .{ .id = 1, .ty = .string } });
            try writeString(b, text);
        }
        try writeFieldHeader(b, .{ .field = .{ .id = 2, .ty = .i32 } });
        try writeI32(b, value.code.toI32());
        try writeFieldHeader(b, .stop);
    }
};

// ---------------------------------------------------------------- framing

pub const Frame = struct {
    /// Validate a signed frame length before allocating its payload.
    pub fn checkLength(lim: Limits, raw: i32) Result(usize, Error) {
        return checkedLength(.frame, lim.max_frame, raw);
    }

    /// Returns the framed bytes, owned by the caller (allocated with `gpa`).
    pub fn encode(gpa: Allocator, lim: Limits, payload: []const u8) Allocator.Error!Result([]u8, Error) {
        if (checkLimit(.frame, lim.max_frame, payload.len)) |e| return .{ .err = e };
        var b = Buffer.init(gpa);
        errdefer b.deinit();
        try writeString(&b, payload);
        return .{ .ok = try b.toOwnedSlice() };
    }

    pub const Step = union(enum) {
        need_more,
        /// `payload` borrows the decoder's buffer and stays valid until the
        /// next `feed` or `deinit` (BORROW_FIELD).
        frame: struct { payload: []const u8, next_offset: usize },
    };

    const State = union(enum) { header, payload: usize, failed: Error };

    /// The incremental frame decoder (OCaml `Frame.t`).
    pub const Decoder = struct {
        limits: Limits,
        buffer: Buffer,
        state: State = .header,
        /// Set after a frame was handed out; the next feed starts afresh.
        handed_out: bool = false,

        pub fn init(gpa: Allocator, lim: Limits) Decoder {
            return .{ .limits = lim, .buffer = Buffer.init(gpa) };
        }

        pub fn deinit(t: *Decoder) void {
            t.buffer.deinit();
        }

        fn append(t: *Decoder, input: []const u8, offset: usize, target: usize) Allocator.Error!usize {
            const pending = target - t.buffer.length();
            const count = @min(pending, input.len - offset);
            try t.buffer.addSlice(input[offset..][0..count]);
            return offset + count;
        }

        fn payload(t: *Decoder, input: []const u8, offset: usize, size: usize) Allocator.Error!Result(Step, Error) {
            const next_offset = try t.append(input, offset, size);
            if (t.buffer.length() < size) return .{ .ok = .need_more };
            t.state = .header;
            t.handed_out = true;
            return .{ .ok = .{ .frame = .{ .payload = t.buffer.contents(), .next_offset = next_offset } } };
        }

        /// Consumes input from `offset` to the next frame boundary or end of
        /// input. On `need_more` supply the next chunk at offset zero. On
        /// `frame` resume with the same chunk at `next_offset` if bytes
        /// remain. Payload bytes are buffered only after validating the full
        /// length prefix. Errors are sticky. An out-of-bounds offset panics
        /// (OCaml `Invalid_argument`).
        pub fn feed(t: *Decoder, input: []const u8, offset: usize) Allocator.Error!Result(Step, Error) {
            if (offset > input.len) @panic("Thrift_wire.Frame.feed");
            if (t.handed_out) {
                t.buffer.clear();
                t.handed_out = false;
            }
            switch (t.state) {
                .failed => |e| return .{ .err = e },
                .payload => |size| return t.payload(input, offset, size),
                .header => {
                    const next = try t.append(input, offset, 4);
                    if (t.buffer.length() < 4) return .{ .ok = .need_more };
                    const raw = std.mem.readInt(i32, t.buffer.contents()[0..4], .big);
                    t.buffer.clear();
                    switch (checkLength(t.limits, raw)) {
                        .err => |e| {
                            t.state = .{ .failed = e };
                            return .{ .err = e };
                        },
                        .ok => |size| {
                            t.state = .{ .payload = size };
                            return t.payload(input, next, size);
                        },
                    }
                },
            }
        }

        /// Check that EOF is at a frame boundary, or report an incomplete frame.
        pub fn finish(t: *Decoder) Result(void, Error) {
            const rest = if (t.handed_out) 0 else t.buffer.length();
            return switch (t.state) {
                .failed => |e| .{ .err = e },
                .header => if (rest == 0) .{ .ok = {} } else .{ .err = .{ .truncated = .{ .offset = 0, .needed = 4, .remaining = rest } } },
                .payload => |needed| .{ .err = .{ .truncated = .{ .offset = 4, .needed = needed, .remaining = rest } } },
            };
        }
    };

    pub const create = Decoder.init;
};

// ---------------------------------------------------------------- RPC

/// Pure request routing and envelope handling for generated RPC code.
///
/// Replies are allocated with the `gpa` passed in and owned by the caller
/// (in practice a per-call arena, ARENA_REQUEST).
pub const Rpc = struct {
    const Code = ApplicationException.Code;

    /// A dispatcher receives the wire message name and the complete unframed
    /// request. The returned reply is also unframed. Any error is a handler
    /// failure (OCaml: an exception) for the transport to classify:
    /// `error.Canceled` propagates, anything else answers `internal_error`.
    pub const Dispatch = struct {
        ctx: *const anyopaque,
        call: *const fn (ctx: *const anyopaque, gpa: Allocator, name: []const u8, request: []const u8) anyerror![]u8,

        pub fn run(d: Dispatch, gpa: Allocator, name: []const u8, request: []const u8) anyerror![]u8 {
            return d.call(d.ctx, gpa, name, request);
        }
    };

    pub fn ClientError(comptime Declared: type, comptime Transport: type) type {
        return union(enum) {
            declared: Declared,
            transport: Transport,
            application: ApplicationException,
            decode: Error,
            invalid_reply,
        };
    }

    pub const NameParts = struct { service: ?[]const u8, method: []const u8 };

    /// Split an optional multiplexed service prefix from the method name.
    pub fn nameParts(name: []const u8) NameParts {
        const index = std.mem.indexOfScalar(u8, name, ':') orelse return .{ .service = null, .method = name };
        return .{ .service = name[0..index], .method = name[index + 1 ..] };
    }

    pub const Envelope = struct { header: MessageHeader, reader: Reader };

    /// Read the bounded message envelope and return the cursor for its body.
    pub fn envelope(lim: Limits, input: []const u8) Result(Envelope, Error) {
        var r = switch (Reader.init(lim, input)) {
            .ok => |r| r,
            .err => |e| return .{ .err = e },
        };
        const header = readMessageHeader(&r) catch return .{ .err = r.failure.? };
        return .{ .ok = .{ .header = header, .reader = r } };
    }

    fn encodeMessage(gpa: Allocator, header: MessageHeader, body: []const u8) Allocator.Error![]u8 {
        var b = Buffer.init(gpa);
        errdefer b.deinit();
        try writeMessageHeader(&b, header);
        try b.addSlice(body);
        return b.toOwnedSlice();
    }

    fn application(gpa: Allocator, name: []const u8, seqid: i32, code: Code) Allocator.Error![]u8 {
        var b = Buffer.init(gpa);
        errdefer b.deinit();
        try writeMessageHeader(&b, .{ .name = name, .seqid = seqid, .message_type = .exception });
        try ApplicationException.write(&b, .{ .message = null, .code = code });
        return b.toOwnedSlice();
    }

    /// Build INTERNAL_ERROR with only the request ID in its message field.
    pub fn internalError(gpa: Allocator, name: []const u8, seqid: i32, request_id: []const u8) Allocator.Error![]u8 {
        var b = Buffer.init(gpa);
        errdefer b.deinit();
        try writeMessageHeader(&b, .{ .name = name, .seqid = seqid, .message_type = .exception });
        try ApplicationException.write(&b, .{ .message = request_id, .code = .internal_error });
        return b.toOwnedSlice();
    }

    /// Build a detail-free application exception for a request. If the
    /// envelope is unreadable, use an empty name and sequence ID zero.
    pub fn errorReply(gpa: Allocator, lim: Limits, request: []const u8, code: Code) Allocator.Error![]u8 {
        return switch (envelope(lim, request)) {
            .ok => |env| application(gpa, nameParts(env.header.name).method, env.header.seqid, code),
            .err => application(gpa, "", 0, code),
        };
    }

    /// Whether a reply carries `protocol_error`.
    pub fn closesConnection(lim: Limits, response: []const u8) bool {
        var env = switch (envelope(lim, response)) {
            .ok => |env| env,
            .err => return false,
        };
        if (env.header.message_type != .exception) return false;
        const e = ApplicationException.read(&env.reader) catch return false;
        return e.code == .protocol_error;
    }

    /// A method handler: decode the arguments from `reader` and, on success,
    /// write the reply struct into `body` (OCaml: return the deferred writer)
    /// and return `.ok`; otherwise return the application error code.
    pub const Handler = struct {
        ctx: *const anyopaque,
        handle: *const fn (ctx: *const anyopaque, gpa: Allocator, method: []const u8, reader: *Reader, body: *Buffer) anyerror!Result(void, Code),
    };

    /// Decode a CALL envelope and write a reply with its method and sequence ID.
    pub fn dispatch(gpa: Allocator, lim: Limits, request: []const u8, handler: Handler) anyerror![]u8 {
        var env = switch (envelope(lim, request)) {
            .ok => |env| env,
            .err => return application(gpa, "", 0, .protocol_error),
        };
        const name = nameParts(env.header.name).method;
        switch (env.header.message_type) {
            .reply, .exception, .oneway => return application(gpa, name, env.header.seqid, .protocol_error),
            .call => {
                var body = Buffer.init(gpa);
                defer body.deinit();
                switch (try handler.handle(handler.ctx, gpa, env.header.name, &env.reader, &body)) {
                    .ok => return encodeMessage(gpa, .{ .name = name, .seqid = env.header.seqid, .message_type = .reply }, body.contents()),
                    .err => |code| return application(gpa, name, env.header.seqid, code),
                }
            },
        }
    }

    /// `method_`: decode the full argument payload before calling a handler.
    /// Returns null (the caller answers `protocol_error`) when decoding fails
    /// or bytes remain.
    pub fn decodeArgs(comptime Args: type, reader_: *Reader, arena: Allocator, decode: fn (*Reader, Allocator) ReadError!Args) Allocator.Error!?Args {
        const args = decode(reader_, arena) catch |e| switch (e) {
            error.Decode => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (reader_.remaining() != 0) return null;
        return args;
    }

    /// Validate the unknown method's argument struct and return its error code.
    pub fn unknown(reader_: *Reader) Code {
        reader_.skip(.@"struct") catch return .protocol_error;
        return if (reader_.remaining() == 0) .unknown_method else .protocol_error;
    }

    const unknown_handler: Handler = .{ .ctx = undefined, .handle = struct {
        fn handle(_: *const anyopaque, _: Allocator, _: []const u8, reader_: *Reader, _: *Buffer) anyerror!Result(void, Code) {
            return .{ .err = unknown(reader_) };
        }
    }.handle };

    pub const Service = struct { name: []const u8, dispatch: Dispatch };

    /// Route by IDL service name. `default` handles unqualified names.
    pub const Router = struct {
        limits: Limits,
        default: ?Dispatch = null,
        services: []const Service,

        pub fn route(self: *const Router, gpa: Allocator, name: []const u8, request: []const u8) anyerror![]u8 {
            const handler: ?Dispatch = if (nameParts(name).service) |service| blk: {
                for (self.services) |s| if (std.mem.eql(u8, s.name, service)) break :blk s.dispatch;
                break :blk null;
            } else self.default;
            if (handler) |d| return d.run(gpa, name, request);
            return dispatch(gpa, self.limits, request, unknown_handler);
        }

        pub fn asDispatch(self: *const Router) Dispatch {
            return .{ .ctx = self, .call = struct {
                fn call(ctx: *const anyopaque, gpa: Allocator, name: []const u8, request: []const u8) anyerror![]u8 {
                    const router: *const Router = @ptrCast(@alignCast(ctx));
                    return router.route(gpa, name, request);
                }
            }.call };
        }
    };

    // --- asynchronous dispatch ----------------------------------------------
    //
    // OCaml handlers run in fibers and may suspend (a long-poll, a store
    // call). Here the transport hands each request out as a `Call` and the
    // handler completes it now or later. `Call` is the transport's in-flight
    // request type (`thrift/transport.zig` `Call`); it must provide
    // `arena: Allocator` (alive until the call completes), `name`,
    // `request`, `reply(*Call, []const u8)` and `fail(*Call, anyerror)`.
    // Cancellation belongs to the transport's `Call` (see its `cancel`): a
    // handler whose call was cancelled must not complete it.

    /// An asynchronous dispatcher: `start` receives each request and
    /// completes its `Call` exactly once, now or later.
    pub fn AsyncDispatch(comptime Call: type) type {
        return struct {
            const Self = @This();
            ctx: *const anyopaque,
            start: *const fn (ctx: *const anyopaque, call: *Call) void,

            pub fn run(self: Self, call: *Call) void {
                self.start(self.ctx, call);
            }

            /// Run a synchronous dispatcher to completion inside `start`. `d`
            /// must outlive its use.
            pub fn fromSync(d: *const Dispatch) Self {
                return .{ .ctx = d, .start = struct {
                    fn start(ctx: *const anyopaque, call: *Call) void {
                        const sync: *const Dispatch = @ptrCast(@alignCast(ctx));
                        const bytes = sync.run(call.arena, call.name, call.request) catch |e| return call.fail(e);
                        call.reply(bytes);
                    }
                }.start };
            }
        };
    }

    /// The reply half of a CALL whose handler completes later: it remembers
    /// the method name and sequence ID and writes the reply envelope into
    /// the call's arena. Complete once with `reply`, `application` or `fail`.
    pub fn Responder(comptime Call: type) type {
        return struct {
            const Self = @This();
            call: *Call,
            /// Identity of the in-flight use of `call`; protects against a
            /// completion arriving after cancellation and storage reuse.
            generation: u64,
            method: []const u8,
            seqid: i32,

            pub fn arena(self: Self) Allocator {
                return self.call.arena;
            }

            /// Reply with a result struct: `encode(*Buffer, value)`.
            pub fn reply(self: Self, encode: anytype, value: anytype) void {
                const bytes = self.encodeReply(encode, value) catch |e| return self.call.failFor(self.generation, e);
                self.call.replyFor(self.generation, bytes);
            }

            fn encodeReply(self: Self, encode: anytype, value: anytype) ![]u8 {
                var body = Buffer.init(self.arena());
                defer body.deinit();
                try encode(&body, value);
                return encodeMessage(self.arena(), .{ .name = self.method, .seqid = self.seqid, .message_type = .reply }, body.contents());
            }

            /// Answer with a detail-free application exception.
            pub fn application(self: Self, code: Code) void {
                const bytes = Rpc.application(self.arena(), self.method, self.seqid, code) catch |e| return self.call.failFor(self.generation, e);
                self.call.replyFor(self.generation, bytes);
            }

            /// Reply with INTERNAL_ERROR carrying a request ID and no details.
            pub fn internalError(self: Self, request_id: []const u8) void {
                const bytes = Rpc.internalError(self.arena(), self.method, self.seqid, request_id) catch |e| return self.call.failFor(self.generation, e);
                self.call.replyFor(self.generation, bytes);
            }

            /// A handler failure (OCaml: an exception), classified by the
            /// transport as for `Dispatch`.
            pub fn fail(self: Self, err: anyerror) void {
                self.call.failFor(self.generation, err);
            }
        };
    }

    pub fn Begun(comptime Call: type) type {
        return struct { responder: Responder(Call), reader: Reader };
    }

    /// The synchronous start of an asynchronous CALL, as `dispatch` does:
    /// decode the envelope. Anything but a readable CALL is answered with
    /// `protocol_error` at once (null). The reader is positioned at the
    /// arguments and borrows `call.request`.
    pub fn beginCall(comptime Call: type, lim: Limits, call: *Call) ?Begun(Call) {
        const env = switch (envelope(lim, call.request)) {
            .ok => |env| env,
            .err => {
                const bytes = application(call.arena, "", 0, .protocol_error) catch |e| {
                    call.fail(e);
                    return null;
                };
                call.reply(bytes);
                return null;
            },
        };
        const responder: Responder(Call) = .{ .call = call, .generation = call.generation, .method = nameParts(env.header.name).method, .seqid = env.header.seqid };
        switch (env.header.message_type) {
            .reply, .exception, .oneway => {
                responder.application(.protocol_error);
                return null;
            },
            .call => return .{ .responder = responder, .reader = env.reader },
        }
    }

    /// `Router` for asynchronous dispatchers.
    pub fn AsyncRouter(comptime Call: type) type {
        return struct {
            const Self = @This();
            pub const Route = struct { name: []const u8, dispatch: AsyncDispatch(Call) };

            limits: Limits,
            default: ?AsyncDispatch(Call) = null,
            services: []const Route,

            pub fn route(self: *const Self, call: *Call) void {
                const target: ?AsyncDispatch(Call) = if (nameParts(call.name).service) |service| blk: {
                    for (self.services) |s| if (std.mem.eql(u8, s.name, service)) break :blk s.dispatch;
                    break :blk null;
                } else self.default;
                if (target) |d| return d.run(call);
                const bytes = dispatch(call.arena, self.limits, call.request, unknown_handler) catch |e| return call.fail(e);
                call.reply(bytes);
            }

            pub fn asDispatch(self: *const Self) AsyncDispatch(Call) {
                return .{ .ctx = self, .start = struct {
                    fn start(ctx: *const anyopaque, call: *Call) void {
                        const router: *const Self = @ptrCast(@alignCast(ctx));
                        router.route(call);
                    }
                }.start };
            }
        };
    }

    /// The unframed CALL message for `name` (`args.write(*Buffer)` encodes
    /// the argument struct). The client half of `invoke`, for asynchronous
    /// transports; the caller owns the bytes.
    pub fn encodeCall(gpa: Allocator, name: []const u8, seqid: i32, args: anytype) Allocator.Error![]u8 {
        var b = Buffer.init(gpa);
        errdefer b.deinit();
        try writeMessageHeader(&b, .{ .name = name, .seqid = seqid, .message_type = .call });
        try args.write(&b);
        return b.toOwnedSlice();
    }

    /// Check an unframed response against the call's name and sequence ID
    /// and decode it with `reply.read(*Reader, gpa)`. The reply half of
    /// `invoke`, for asynchronous transports.
    pub fn decodeReply(
        comptime T: type,
        comptime Declared: type,
        comptime Transport: type,
        gpa: Allocator,
        lim: Limits,
        seqid: i32,
        name: []const u8,
        response: []const u8,
        reply: anytype,
    ) Allocator.Error!Result(T, ClientError(Declared, Transport)) {
        const R = Result(T, ClientError(Declared, Transport));
        var env = switch (envelope(lim, response)) {
            .ok => |env| env,
            .err => |e| return R{ .err = .{ .decode = e } },
        };
        if (!std.mem.eql(u8, nameParts(name).method, env.header.name) or seqid != env.header.seqid)
            return R{ .err = .invalid_reply };
        switch (env.header.message_type) {
            .call, .oneway => return R{ .err = .invalid_reply },
            .exception => {
                const e = ApplicationException.read(&env.reader) catch return R{ .err = .{ .decode = env.reader.failure.? } };
                return R{ .err = if (env.reader.remaining() == 0) .{ .application = e } else .invalid_reply };
            },
            .reply => {
                const result = reply.read(&env.reader, gpa) catch |e| switch (e) {
                    error.Decode => return R{ .err = .{ .decode = env.reader.failure.? } },
                    error.OutOfMemory => return error.OutOfMemory,
                };
                return if (env.reader.remaining() == 0) result else R{ .err = .invalid_reply };
            },
        }
    }

    /// Exchange unframed messages, checking reply name, sequence ID and type.
    ///
    /// `transport.call(gpa, request)` returns
    /// `Allocator.Error!Result([]const u8, Transport)`; `args.write(*Buffer)`
    /// encodes the argument struct; `reply.read(*Reader, gpa)` returns
    /// `ReadError!Result(T, ClientError(Declared, Transport))`.
    pub fn invoke(
        comptime T: type,
        comptime Declared: type,
        comptime Transport: type,
        gpa: Allocator,
        lim: Limits,
        transport: anytype,
        seqid: i32,
        name: []const u8,
        args: anytype,
        reply: anytype,
    ) Allocator.Error!Result(T, ClientError(Declared, Transport)) {
        const request = try encodeCall(gpa, name, seqid, args);
        defer gpa.free(request);
        const response = switch (try transport.call(gpa, request)) {
            .ok => |bytes| bytes,
            .err => |e| return .{ .err = .{ .transport = e } },
        };
        return decodeReply(T, Declared, Transport, gpa, lim, seqid, name, response, reply);
    }
};

// PORT STATUS
// source: lib/thrift_wire/thrift_wire.ml (+ .mli)
// todos: 0    confidence: medium
// note: reader errors via Reader.failure; Rpc closures → Dispatch/Handler structs and
//       comptime duck-typed invoke; Rpc is exercised by the lns_rpc / thrift_eio ports
