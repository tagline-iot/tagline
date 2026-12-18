//! Conversion between the IDL's `common.Timestamp` (ms since the Unix
//! epoch, UTC) and the text timestamps of `lns_store` rows: SQLite
//! CURRENT_TIMESTAMP ("YYYY-MM-DD HH:MM:SS") and
//! strftime('%Y-%m-%d %H:%M:%f') ("YYYY-MM-DD HH:MM:SS.SSS"). Pure.
//! OCaml `lib/lns_rpc/timestamp.ml`.

const std = @import("std");

/// 9999-12-31 23:59:59.999 UTC.
pub const max_ms: i64 = 253402300799999;
const ms_per_day: i64 = 86_400_000;

/// Howard Hinnant's days_from_civil for the proleptic Gregorian calendar;
/// days since 1970-01-01 (inputs here are years >= 1970).
fn daysFromCivil(year_in: i64, month: i64, day: i64) i64 {
    const year = if (month <= 2) year_in - 1 else year_in;
    const era = @divTrunc(year, 400);
    const yoe = year - era * 400;
    const mp = @rem(month + 9, 12);
    const doy = @divTrunc(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

const Civil = struct { year: i64, month: i64, day: i64 };

fn civilFromDays(days: i64) Civil {
    const z = days + 719468;
    const era = @divTrunc(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const day = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{ .year = yoe + era * 400 + @as(i64, if (month <= 2) 1 else 0), .month = month, .day = day };
}

/// "YYYY-MM-DD HH:MM:SS.SSS". `error.InvalidArgument` outside 0..max_ms.
pub fn toSql(ms: i64, buf: *[23]u8) error{InvalidArgument}![]const u8 {
    if (ms < 0 or ms > max_ms) return error.InvalidArgument;
    const c = civilFromDays(@divTrunc(ms, ms_per_day));
    const rest = @rem(ms, ms_per_day);
    const u = struct {
        fn n(v: i64) u64 {
            return @intCast(v);
        }
    }.n;
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}", .{
        u(c.year),                     u(c.month),                           u(c.day),
        u(@divTrunc(rest, 3_600_000)), u(@rem(@divTrunc(rest, 60_000), 60)), u(@rem(@divTrunc(rest, 1000), 60)),
        u(@rem(rest, 1000)),
    }) catch unreachable;
}

fn digits(text: []const u8, start: usize, length: usize) ?i64 {
    var value: i64 = 0;
    for (text[start .. start + length]) |ch| {
        if (ch < '0' or ch > '9') return null;
        value = value * 10 + (ch - '0');
    }
    return value;
}

fn daysInMonth(year: i64, month: i64) i64 {
    return switch (month) {
        2 => if ((@rem(year, 4) == 0 and @rem(year, 100) != 0) or @rem(year, 400) == 0) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// Either stored form, years 1970 to 9999; null otherwise.
pub fn ofSql(text: []const u8) ?i64 {
    const millis: i64 = switch (text.len) {
        19 => 0,
        23 => if (text[19] == '.') digits(text, 20, 3) orelse return null else return null,
        else => return null,
    };
    if (text[4] != '-' or text[7] != '-' or text[10] != ' ' or text[13] != ':' or text[16] != ':') return null;
    const year = digits(text, 0, 4) orelse return null;
    const month = digits(text, 5, 2) orelse return null;
    const day = digits(text, 8, 2) orelse return null;
    const hour = digits(text, 11, 2) orelse return null;
    const minute = digits(text, 14, 2) orelse return null;
    const second = digits(text, 17, 2) orelse return null;
    if (year < 1970 or month < 1 or month > 12 or day < 1 or day > daysInMonth(year, month)) return null;
    if (hour >= 24 or minute >= 60 or second >= 60) return null;
    const ms = (((hour * 60 + minute) * 60) + second) * 1000 + millis;
    return daysFromCivil(year, month, day) * ms_per_day + ms;
}

// PORT STATUS
// source: lib/lns_rpc/timestamp.ml (+ .mli)
// todos: 0    confidence: high
// note: `to_sql` writes into a caller buffer; `Invalid_argument` →
//       `error.InvalidArgument`
