const std = @import("std");
const Aes = std.crypto.core.aes.Aes128;

pub fn create(out: *[16]u8, msg: []const u8, key: *const [16]u8) void {
    var ctx = Aes.initEnc(key.*);
    var zero: [16]u8 = @splat(0);
    var k1: [16]u8 = undefined;
    ctx.encrypt(&k1, &zero);
    k1 = double(k1);
    const k2 = double(k1);
    var buf: [16]u8 = @splat(0);
    var pos: usize = 0;
    var input = msg;
    while (input.len > 16) {
        for (&buf, 0..) |*b, i| b.* ^= input[i];
        ctx.encrypt(&buf, &buf);
        input = input[16..];
    }
    for (buf[pos..][0..input.len], 0..) |*b, i| b.* ^= input[i];
    pos += input.len;
    var last = if (pos == 16) k1 else k2;
    if (pos != 16) last[pos] ^= 0x80;
    for (&last, 0..) |*b, i| b.* ^= buf[i];
    ctx.encrypt(out, &last);
}

fn double(input: [16]u8) [16]u8 {
    const value = std.mem.readInt(u128, &input, .big);
    var out: [16]u8 = undefined;
    std.mem.writeInt(u128, &out, (value << 1) ^ (0x87 & -%(value >> 127)), .big);
    return out;
}
