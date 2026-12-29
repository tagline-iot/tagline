//! Port of test/thrift_gen/compat_test.sh: `thrift_gen compat` accepts
//! compatible snapshots and reports every breaking change, located.

const std = @import("std");
const testing = std.testing;
const thrift_gen = @import("../thrift_gen.zig");

const old_types_shared =
    \\typedef i32 Count
    \\struct Item { 1: required Count count }
;

const old_api =
    \\include "types/shared.thrift"
    \\enum Mode { First = 1, Second = 2 }
    \\struct Record {
    \\  1: required string removed,
    \\  2: required i32 moved,
    \\  3: optional string promoted,
    \\  4: required map<Mode, list<shared.Count>> changed,
    \\  5: optional shared.Item item,
    \\  6: optional binary replaced,
    \\}
    \\exception Problem { 1: optional string message }
    \\exception Failure {}
    \\service Example {
    \\  i32 dropped(),
    \\  i32 run(1: optional shared.Count count, 2: optional i32 other)
    \\    throws (1: Problem problem, 2: Failure failure),
    \\  void reset(),
    \\  i32 counted(),
    \\}
;

const compatible_api =
    \\// Declaration order, aliases and source locations do not affect comparison.
    \\include "types/shared.thrift"
    \\enum Mode { Third = 3, Second = 2, First = 1 }
    \\exception Problem { 1: optional string message }
    \\exception Failure {}
    \\struct Record {
    \\  5: optional shared.Item item,
    \\  4: required map<Mode, list<i32>> changed,
    \\  3: optional string promoted,
    \\  2: required i32 moved,
    \\  1: required string removed,
    \\  6: optional binary replaced,
    \\  10: optional bool added,
    \\}
    \\service Example {
    \\  i32 run(2: optional i32 other, 1: optional i32 count, 3: optional i64 extra)
    \\    throws (2: Failure failure, 1: Problem problem),
    \\  i32 dropped(),
    \\  i32 added(),
    \\  i32 counted(),
    \\  void reset(),
    \\}
;

const breaking_types_shared =
    \\typedef i64 Count
    \\struct Item { 1: required Count count }
;

const breaking_api =
    \\include "types/shared.thrift"
    \\enum Mode { First = 1 }
    \\struct Record {
    \\  9: required i32 moved,
    \\  3: required string promoted,
    \\  4: required map<Mode, list<shared.Count>> changed,
    \\  5: optional shared.Item item,
    \\  6: optional binary replacement,
    \\  10: required bool added,
    \\}
    \\exception Problem { 1: required string message }
    \\exception Failure {}
    \\service Example {
    \\  i64 run(1: required shared.Count count, 8: optional i32 other)
    \\    throws (2: Problem problem),
    \\  i32 reset(),
    \\  void counted(),
    \\}
;

const expected =
    \\Mode.Second: enum value 2 removed or changed
    \\Record.removed: field ID 1 removed
    \\Record.moved: field ID renumbered from 2 to 9
    \\Record.promoted: field became required
    \\Record.changed: type changed
    \\Record.replaced: field ID 6 reused by replacement
    \\Record.added: new field must be optional
    \\Problem.message: field became required
    \\Example.dropped: method removed
    \\Example.run return: type changed
    \\Example.run arguments.count: type changed
    \\Example.run arguments.count: field became required
    \\Example.run arguments.other: field ID renumbered from 2 to 8
    \\Example.run: throws changed
    \\Example.reset return: type changed
    \\Example.counted return: type changed
    \\Count: type changed
    \\Item.count: type changed
;

fn write(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.createDirPath(testing.io, d);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

fn compat(arena: std.mem.Allocator, root: []const u8, old: []const u8, new: []const u8) !struct { ok: bool, message: []const u8 } {
    var sink: std.Io.Writer.Allocating = .init(arena);
    var message: []const u8 = "";
    const args = [_][]const u8{ "thrift_gen", "compat", try std.fs.path.join(arena, &.{ root, old }), try std.fs.path.join(arena, &.{ root, new }) };
    const ok = try thrift_gen.run(arena, testing.io, &args, &sink.writer, &message);
    return .{ .ok = ok, .message = message };
}

/// Strips each line's `file:line:column: ` prefix (the script's sed).
fn stripLocations(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        const at = std.mem.indexOf(u8, line, ".thrift:") orelse {
            try out.writer.writeAll(line);
            continue;
        };
        var i = at + ".thrift:".len;
        var colons: usize = 0;
        while (i < line.len and colons < 2) : (i += 1) {
            if (line[i] == ':') colons += 1;
        }
        try out.writer.writeAll(std.mem.trimStart(u8, line[i..], " "));
    }
    return out.written();
}

test "thrift_gen compat" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try write(tmp.dir, "old/types/shared.thrift", old_types_shared);
    try write(tmp.dir, "old/api.thrift", old_api);
    try write(tmp.dir, "compatible/types/shared.thrift", old_types_shared);
    try write(tmp.dir, "compatible/api.thrift", compatible_api);
    try write(tmp.dir, "breaking/types/shared.thrift", breaking_types_shared);
    try write(tmp.dir, "breaking/api.thrift", breaking_api);

    const compatible = try compat(arena, root, "old", "compatible");
    if (!compatible.ok) std.debug.print("{s}\n", .{compatible.message});
    try testing.expect(compatible.ok);

    const breaking = try compat(arena, root, "old", "breaking");
    try testing.expect(!breaking.ok);
    try testing.expectEqualStrings(expected, try stripLocations(arena, breaking.message));

    try write(tmp.dir, "old/removed.thrift", old_api);
    const removed = try compat(arena, root, "old", "compatible");
    try testing.expect(!removed.ok);
    try testing.expect(std.mem.indexOf(u8, removed.message, "removed.thrift:1:1: removed.thrift: IDL file removed") != null);
}
