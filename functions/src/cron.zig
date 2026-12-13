//! Cron schedules for workers (ADR-0008): the standard five fields, in UTC.
//!
//!     ┌ minute (0-59)
//!     │ ┌ hour (0-23)
//!     │ │ ┌ day of month (1-31)
//!     │ │ │ ┌ month (1-12 or jan-dec)
//!     │ │ │ │ ┌ day of week (0-7 or sun-sat; 0 and 7 are Sunday)
//!     * * * * *
//!
//! Each field is `*` or a comma-separated list of `n`, `a-b`, `*/s`, `a-b/s`
//! and `a/s` (from `a` to the end of the range). The macros `@yearly`
//! (`@annually`), `@monthly`, `@weekly`, `@daily` (`@midnight`) and
//! `@hourly` are accepted. As in Vixie cron, when both day fields are
//! restricted a day matches either; when one starts with `*`, only the
//! other applies.

const std = @import("std");

pub const max_expression_bytes = 128;

pub const Error = error{InvalidSchedule};

pub const Schedule = struct {
    minutes: u64 = 0,
    hours: u32 = 0,
    /// Bits 1-31.
    days: u32 = 0,
    /// Bits 1-12.
    months: u16 = 0,
    /// Bits 0-6, Sunday is 0.
    weekdays: u8 = 0,
    days_any: bool = false,
    weekdays_any: bool = false,

    /// The first scheduled time strictly after `after_ms`, in milliseconds
    /// since the epoch (UTC). Null if there is none within 400 years, which
    /// `parse` rules out.
    pub fn next(self: Schedule, after_ms: i64) ?i64 {
        const minute_ms = std.time.ms_per_min;
        const start = @divFloor(after_ms, minute_ms) + 1; // minutes since the epoch
        const first_day = @divFloor(start, 24 * 60);
        var minute_of_day: i64 = @mod(start, 24 * 60);
        var day = first_day;
        // The Gregorian calendar repeats every 400 years (146097 days).
        while (day < first_day + 146_097 + 7) : (day += 1) {
            defer minute_of_day = 0;
            if (!self.matchesDay(day)) continue;
            while (minute_of_day < 24 * 60) : (minute_of_day += 1) {
                const hour: u5 = @intCast(@divFloor(minute_of_day, 60));
                const minute: u6 = @intCast(@mod(minute_of_day, 60));
                if (self.hours & (@as(u32, 1) << hour) == 0) {
                    minute_of_day = (@as(i64, hour) + 1) * 60 - 1;
                    continue;
                }
                if (self.minutes & (@as(u64, 1) << minute) != 0) return (day * 24 * 60 + minute_of_day) * minute_ms;
            }
        }
        return null;
    }

    fn matchesDay(self: Schedule, day: i64) bool {
        const date = civilFromDays(day);
        if (self.months & (@as(u16, 1) << date.month) == 0) return false;
        const weekday: u3 = @intCast(@mod(day + 4, 7)); // 1970-01-01 was a Thursday
        const by_day = self.days & (@as(u32, 1) << date.day) != 0;
        const by_weekday = self.weekdays & (@as(u8, 1) << weekday) != 0;
        if (self.days_any and self.weekdays_any) return true;
        if (self.days_any) return by_weekday;
        if (self.weekdays_any) return by_day;
        return by_day or by_weekday;
    }
};

const Field = struct { min: u8, max: u8, names: []const []const u8 = &.{} };

const month_names = [_][]const u8{ "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" };
const weekday_names = [_][]const u8{ "sun", "mon", "tue", "wed", "thu", "fri", "sat" };

const fields = [5]Field{
    .{ .min = 0, .max = 59 },
    .{ .min = 0, .max = 23 },
    .{ .min = 1, .max = 31 },
    .{ .min = 1, .max = 12, .names = &month_names },
    .{ .min = 0, .max = 7, .names = &weekday_names },
};

const macros = [_]struct { name: []const u8, expression: []const u8 }{
    .{ .name = "@yearly", .expression = "0 0 1 1 *" },
    .{ .name = "@annually", .expression = "0 0 1 1 *" },
    .{ .name = "@monthly", .expression = "0 0 1 * *" },
    .{ .name = "@weekly", .expression = "0 0 * * 0" },
    .{ .name = "@daily", .expression = "0 0 * * *" },
    .{ .name = "@midnight", .expression = "0 0 * * *" },
    .{ .name = "@hourly", .expression = "0 * * * *" },
};

/// Validate an expression. One that can never fire (`0 0 30 2 *`) is
/// invalid.
pub fn parse(expression: []const u8) Error!Schedule {
    if (expression.len == 0 or expression.len > max_expression_bytes) return error.InvalidSchedule;
    const trimmed = std.mem.trim(u8, expression, " \t");
    for (macros) |macro| {
        if (std.ascii.eqlIgnoreCase(trimmed, macro.name)) return parse(macro.expression);
    }
    var schedule = Schedule{};
    var parts = std.mem.tokenizeAny(u8, trimmed, " \t");
    var masks: [5]u64 = undefined;
    for (fields, 0..) |field, index| {
        const text = parts.next() orelse return error.InvalidSchedule;
        masks[index] = try parseField(text, field);
        if (index == 2) schedule.days_any = text[0] == '*';
        if (index == 4) schedule.weekdays_any = text[0] == '*';
    }
    if (parts.next() != null) return error.InvalidSchedule;
    schedule.minutes = masks[0];
    schedule.hours = @intCast(masks[1]);
    schedule.days = @intCast(masks[2]);
    schedule.months = @intCast(masks[3]);
    // 7 is another name for Sunday.
    schedule.weekdays = @intCast((masks[4] | (masks[4] >> 7)) & 0x7f);
    if (schedule.next(0) == null) return error.InvalidSchedule;
    return schedule;
}

/// Write the expression with single spaces between fields; macros stay as
/// written, in lowercase.
pub fn normalize(buffer: *[max_expression_bytes]u8, expression: []const u8) Error![]const u8 {
    _ = try parse(expression);
    var len: usize = 0;
    var parts = std.mem.tokenizeAny(u8, expression, " \t");
    while (parts.next()) |part| {
        if (len != 0) {
            buffer[len] = ' ';
            len += 1;
        }
        for (part) |byte| {
            buffer[len] = std.ascii.toLower(byte);
            len += 1;
        }
    }
    return buffer[0..len];
}

fn parseField(text: []const u8, field: Field) Error!u64 {
    var mask: u64 = 0;
    var items = std.mem.splitScalar(u8, text, ',');
    while (items.next()) |item| {
        if (item.len == 0) return error.InvalidSchedule;
        var range = item;
        var step: u8 = 1;
        if (std.mem.findScalar(u8, item, '/')) |slash| {
            range = item[0..slash];
            step = std.fmt.parseInt(u8, item[slash + 1 ..], 10) catch return error.InvalidSchedule;
            if (step == 0) return error.InvalidSchedule;
        }
        var low: u8 = undefined;
        var high: u8 = undefined;
        if (std.mem.eql(u8, range, "*")) {
            low = field.min;
            high = field.max;
        } else if (std.mem.findScalar(u8, range, '-')) |dash| {
            low = try value(range[0..dash], field);
            high = try value(range[dash + 1 ..], field);
            if (high < low) return error.InvalidSchedule;
        } else {
            low = try value(range, field);
            high = if (step != 1) field.max else low;
        }
        var current = low;
        while (current <= high) : (current += step) {
            mask |= @as(u64, 1) << @intCast(current);
            if (@as(u16, current) + step > 255) break;
        }
    }
    return mask;
}

fn value(text: []const u8, field: Field) Error!u8 {
    for (field.names, 0..) |name, index| {
        if (std.ascii.eqlIgnoreCase(text, name)) return @as(u8, @intCast(index)) + field.min;
    }
    const number = std.fmt.parseInt(u8, text, 10) catch return error.InvalidSchedule;
    if (number < field.min or number > field.max) return error.InvalidSchedule;
    return number;
}

const Date = struct { year: i64, month: u4, day: u5 };

/// Howard Hinnant's `civil_from_days`.
fn civilFromDays(days: i64) Date {
    const z = days + 719_468;
    const era = @divFloor(z, 146_097);
    const doe = z - era * 146_097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36_524) - @divFloor(doe, 146_096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{ .year = yoe + era * 400 + @as(i64, if (month <= 2) 1 else 0), .month = @intCast(month), .day = @intCast(day) };
}

const testing = std.testing;

/// Milliseconds for a UTC date and time, for tests.
fn at(year: i64, month: i64, day: i64, hour: i64, minute: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = if (month > 2) month - 3 else month + 9;
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146_097 + doe - 719_468;
    return ((days * 24 + hour) * 60 + minute) * std.time.ms_per_min;
}

test "dates convert both ways" {
    try testing.expectEqual(@as(i64, 0), at(1970, 1, 1, 0, 0));
    const leap = civilFromDays(@divExact(at(2028, 2, 29, 0, 0), std.time.ms_per_day));
    try testing.expectEqual(Date{ .year = 2028, .month = 2, .day = 29 }, leap);
}

test "next follows fields, steps, lists and names" {
    const now = at(2026, 12, 13, 10, 7) + 30_000; // a Sunday, 10:07:30
    try testing.expectEqual(at(2026, 12, 13, 10, 8), (try parse("* * * * *")).next(now).?);
    try testing.expectEqual(at(2026, 12, 13, 10, 10), (try parse("*/5 * * * *")).next(now).?);
    try testing.expectEqual(at(2026, 12, 13, 11, 0), (try parse("@hourly")).next(now).?);
    try testing.expectEqual(at(2026, 12, 14, 0, 0), (try parse("@daily")).next(now).?);
    try testing.expectEqual(at(2026, 12, 14, 9, 30), (try parse("30 9 * * mon-fri")).next(now).?);
    try testing.expectEqual(at(2026, 12, 13, 17, 15), (try parse("15 9,17 * * *")).next(now).?);
    try testing.expectEqual(at(2027, 1, 1, 0, 0), (try parse("@yearly")).next(now).?);
    try testing.expectEqual(at(2027, 3, 1, 6, 0), (try parse("0 6 1 MAR *")).next(now).?);
    try testing.expectEqual(at(2026, 12, 20, 0, 0), (try parse("0 0 * * 7")).next(now).?);
    try testing.expectEqual(at(2028, 2, 29, 12, 0), (try parse("0 12 29 2 *")).next(now).?);
    // Both day fields restricted: either matches (the 15th, or a Monday).
    try testing.expectEqual(at(2026, 12, 14, 0, 0), (try parse("0 0 15 * 1")).next(now).?);
    try testing.expectEqual(at(2026, 12, 15, 0, 0), (try parse("0 0 15 * 1")).next(at(2026, 12, 14, 0, 0)).?);
    // Strictly after: a time on the boundary is not returned again.
    try testing.expectEqual(at(2026, 12, 13, 10, 15), (try parse("*/5 * * * *")).next(at(2026, 12, 13, 10, 10)).?);
}

test "invalid expressions are rejected" {
    for ([_][]const u8{ "", "* * * *", "* * * * * *", "60 * * * *", "* 24 * * *", "* * 0 * *", "* * * 13 *", "* * * * 8", "*/0 * * * *", "5-1 * * * *", "a * * * *", "1,,2 * * * *", "0 0 30 2 *", "@reboot" }) |expression| {
        testing.expectError(error.InvalidSchedule, parse(expression)) catch |err| {
            std.debug.print("accepted: {s}\n", .{expression});
            return err;
        };
    }
    var buffer: [max_expression_bytes]u8 = undefined;
    try testing.expectEqualStrings("*/5 9-17 * * mon-fri", try normalize(&buffer, "  */5\t9-17 * *  MON-FRI "));
}
