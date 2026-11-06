const std = @import("std");

/// Percent-decode `src` into `dst`, returning the decoded slice.
///
/// Decoding never grows the input (each `%XX` triple becomes one byte), so
/// `dst` may alias `src` for in-place decoding. `dst.len` must be at least
/// `src.len`. When `plus_as_space` is true, `+` is decoded to a space, matching
/// the `application/x-www-form-urlencoded` convention used in query strings.
pub fn percentDecodeInto(dst: []u8, src: []const u8, plus_as_space: bool) ![]u8 {
    std.debug.assert(dst.len >= src.len);

    var out: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == '%') {
            if (i + 2 >= src.len) return error.InvalidPercentEncoding;
            const hi = std.fmt.charToDigit(src[i + 1], 16) catch return error.InvalidPercentEncoding;
            const lo = std.fmt.charToDigit(src[i + 2], 16) catch return error.InvalidPercentEncoding;
            dst[out] = @as(u8, hi) << 4 | lo;
            i += 3;
        } else if (ch == '+' and plus_as_space) {
            dst[out] = ' ';
            i += 1;
        } else {
            dst[out] = ch;
            i += 1;
        }
        out += 1;
    }

    return dst[0..out];
}

/// Percent-decode `src` into a freshly allocated slice owned by the caller.
pub fn percentDecodeAlloc(allocator: std.mem.Allocator, src: []const u8, plus_as_space: bool) ![]u8 {
    const buf = try allocator.alloc(u8, src.len);
    errdefer allocator.free(buf);
    const decoded = try percentDecodeInto(buf, src, plus_as_space);
    // Shrink to the decoded length so the caller frees the exact allocation.
    if (decoded.len == buf.len) return buf;
    return allocator.realloc(buf, decoded.len);
}

test "percentDecodeInto decodes triples and passes through literals" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a b/c", try percentDecodeInto(&buf, "a%20b%2Fc", false));
    try std.testing.expectEqualStrings("hello", try percentDecodeInto(&buf, "hello", false));
    try std.testing.expectEqualStrings("café", try percentDecodeInto(&buf, "caf%C3%A9", false));
}

test "percentDecodeInto honours plus_as_space only when requested" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a b", try percentDecodeInto(&buf, "a+b", true));
    try std.testing.expectEqualStrings("a+b", try percentDecodeInto(&buf, "a+b", false));
}

test "percentDecodeInto supports in-place decoding" {
    var buf = "a%20b".*;
    const decoded = try percentDecodeInto(&buf, &buf, false);
    try std.testing.expectEqualStrings("a b", decoded);
}

test "percentDecodeInto rejects malformed escapes" {
    var buf: [64]u8 = undefined;
    try std.testing.expectError(error.InvalidPercentEncoding, percentDecodeInto(&buf, "%2", false));
    try std.testing.expectError(error.InvalidPercentEncoding, percentDecodeInto(&buf, "%2G", false));
    try std.testing.expectError(error.InvalidPercentEncoding, percentDecodeInto(&buf, "abc%", false));
}

test "percentDecodeAlloc returns an owned slice" {
    const decoded = try percentDecodeAlloc(std.testing.allocator, "a%2Bb+c", true);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("a+b c", decoded);
}
