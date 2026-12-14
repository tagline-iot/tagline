//! Build tool: applies this package's changes to the vendored quickjs-ng
//! sources and writes the patched copies that the build compiles.
//!
//!     patch-quickjs <upstream-dir> <out-dir> [change.diff ...]
//!
//! It reads `quickjs.c`, `quickjs.h` and `quickjs-opcode.h` from the
//! upstream directory, applies each unified diff in `patches/` (ADR-0013
//! Engine hooks), then the text patches below, and writes the three files
//! to the output directory. Every change replaces one exact piece of text:
//! a hunk's context and removed lines, or a patch's `find`. That text must
//! occur exactly once, so an engine upgrade that moves or changes it fails
//! the build here, rather than silently dropping the change. Remove a
//! change when upstream carries it.

const std = @import("std");

const Patch = struct {
    /// Why the patch exists; printed when it no longer applies.
    reason: []const u8,
    find: []const u8,
    replace: []const u8,
    /// How many times `find` occurs; each is replaced. Exactly once for
    /// most patches.
    count: usize = 1,
};

/// Text patches to `quickjs.c`, applied after the diffs.
///
/// ADR-0012 Errors: quickjs-ng (0.11 through 0.18) records source positions only at
/// expression statements, calls, binary operators and `throw`. An error
/// raised by `return x.a.b`, `const v = o[k].f` or a property read inside
/// an expression is reported at the previous recorded position, often the
/// function's first line. These record the position of property reads and
/// of `return` expressions. OP_source_loc is a pseudo-op: it becomes a line
/// table entry and adds no instruction, and the peephole optimizer skips it.
const patches = [_]Patch{
    // patches/debugger-api.diff: reading, setting and evaluating in a frame
    // accepted only plain functions. The frame of an async function or a
    // generator holds a function of another class, which has bytecode all
    // the same, so its variables were hidden and evaluation failed with "is
    // not a JS function". Accept every class with bytecode.
    .{
        .reason = "declare js_class_has_bytecode before the debugger API uses it",
        .find =
        \\static void free_function_bytecode(JSRuntime *rt, JSFunctionBytecode *b);
        ,
        .replace =
        \\static void free_function_bytecode(JSRuntime *rt, JSFunctionBytecode *b);
        \\static bool js_class_has_bytecode(JSClassID class_id);
        ,
    },
    .{
        .reason = "frame variables of async functions and generators",
        .find =
        \\    JSObject *p = JS_VALUE_GET_OBJ(func);
        \\    if (p->class_id != JS_CLASS_BYTECODE_FUNCTION)
        \\        return 0;
        ,
        .replace =
        \\    JSObject *p = JS_VALUE_GET_OBJ(func);
        \\    if (!js_class_has_bytecode(p->class_id))
        \\        return 0;
        ,
    },
    .{
        .reason = "setting a frame variable in async functions and generators",
        .find =
        \\    JSObject *p = JS_VALUE_GET_OBJ(func);
        \\    if (p->class_id != JS_CLASS_BYTECODE_FUNCTION) {
        \\        JS_FreeValue(ctx, value);
        \\        return -1;
        \\    }
        ,
        .replace =
        \\    JSObject *p = JS_VALUE_GET_OBJ(func);
        \\    if (!js_class_has_bytecode(p->class_id)) {
        \\        JS_FreeValue(ctx, value);
        \\        return -1;
        \\    }
        ,
    },
    .{
        .reason = "evaluating in the frame of an async function or a generator",
        .find =
        \\    JSObject *p = JS_VALUE_GET_OBJ(target->cur_func);
        \\    if (p->class_id != JS_CLASS_BYTECODE_FUNCTION)
        ,
        .replace =
        \\    JSObject *p = JS_VALUE_GET_OBJ(target->cur_func);
        \\    if (!js_class_has_bytecode(p->class_id))
        ,
    },
    .{
        // patches/debugger-api.diff: JS_EvalInStackFrame starts the scope
        // chain at the first variable of the deepest scope, but a scope's
        // variables are linked from the last declared back to the first, so
        // later `let`/`const` bindings of that scope were not visible
        // (`let a; let b;` saw only `a`). Start from the last one.
        .reason = "frame eval sees every binding of the innermost scope",
        .find =
        \\        if (vd->scope_level > max_level) {
        \\            max_level = vd->scope_level;
        \\            scope_idx = i;
        \\        }
        ,
        .replace =
        \\        if (vd->scope_level > 0 && vd->scope_level >= max_level) {
        \\            max_level = vd->scope_level;
        \\            scope_idx = i;
        \\        }
        ,
    },
    .{
        .reason = "position of `.name` property reads",
        .find =
        \\                    if (has_optional_chain) {
        \\                        optional_chain_test(s, &optional_chaining_label, 1);
        \\                    }
        \\                    emit_op(s, OP_get_field);
        \\                    emit_atom(s, s->token.u.ident.atom);
        ,
        .replace =
        \\                    if (has_optional_chain) {
        \\                        optional_chain_test(s, &optional_chaining_label, 1);
        \\                    }
        \\                    emit_source_loc(s);
        \\                    emit_op(s, OP_get_field);
        \\                    emit_atom(s, s->token.u.ident.atom);
        ,
    },
    .{
        .reason = "position of `[key]` element reads",
        .find =
        \\        parse_array_access:
        \\            prev_op = get_prev_opcode(fd);
        \\            if (has_optional_chain) {
        \\                optional_chain_test(s, &optional_chaining_label, 1);
        \\            }
        \\            if (next_token(s))
        \\                return -1;
        \\            if (js_parse_expr(s))
        \\                return -1;
        \\            if (js_parse_expect(s, ']'))
        \\                return -1;
        \\            if (prev_op == OP_get_super) {
        \\                emit_op(s, OP_get_super_value);
        \\            } else {
        \\                emit_op(s, OP_get_array_el);
        \\            }
        ,
        .replace =
        \\        parse_array_access:
        \\            prev_op = get_prev_opcode(fd);
        \\            if (has_optional_chain) {
        \\                optional_chain_test(s, &optional_chaining_label, 1);
        \\            }
        \\            {
        \\            int access_line = s->token.line_num;
        \\            int access_col = s->token.col_num;
        \\            if (next_token(s))
        \\                return -1;
        \\            if (js_parse_expr(s))
        \\                return -1;
        \\            if (js_parse_expect(s, ']'))
        \\                return -1;
        \\            dbuf_putc(&fd->byte_code, OP_source_loc);
        \\            dbuf_put_u32(&fd->byte_code, access_line);
        \\            dbuf_put_u32(&fd->byte_code, access_col);
        \\            }
        \\            if (prev_op == OP_get_super) {
        \\                emit_op(s, OP_get_super_value);
        \\            } else {
        \\                emit_op(s, OP_get_array_el);
        \\            }
        ,
    },
    .{
        .reason = "position of `return` expressions",
        .find =
        \\        if (s->token.val != ';' && s->token.val != '}' && !s->got_lf) {
        \\            if (js_parse_expr(s))
        \\                goto fail;
        \\            emit_return(s, true);
        ,
        .replace =
        \\        if (s->token.val != ';' && s->token.val != '}' && !s->got_lf) {
        \\            emit_source_loc(s);
        \\            if (js_parse_expr(s))
        \\                goto fail;
        \\            emit_return(s, true);
        ,
    },
    .{
        // patches/debugger-catch.diff: JS_DebugFrameCatches reads a frame's
        // stack up to the stack pointer it last recorded. A frame records
        // its PC before every call out and wherever an exception can leave
        // it; record the stack pointer with it. 67 places in quickjs-ng
        // 0.18, and the one debugger-frames.diff adds to OP_throw.
        .reason = "record the stack pointer with the PC, for JS_DebugFrameCatches",
        .find = "sf->cur_pc = pc;",
        .replace = "sf->cur_pc = pc; sf->debug_sp = sp;",
        .count = 68,
    },
};

/// The files the build takes from the upstream directory; diffs may change
/// only these.
const patched_files = [_][]const u8{ "quickjs.c", "quickjs.h", "quickjs-opcode.h" };

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.gpa;
    const io = init.io;
    var arguments = std.process.Args.Iterator.init(init.minimal.args);
    _ = arguments.next();
    const in_dir_path = arguments.next() orelse return usage();
    const out_dir_path = arguments.next() orelse return usage();

    const cwd = std.Io.Dir.cwd();
    var in_dir = try cwd.openDir(io, in_dir_path, .{});
    defer in_dir.close(io);
    var sources: [patched_files.len][]u8 = undefined;
    for (patched_files, &sources) |name, *source| {
        source.* = try in_dir.readFileAlloc(io, name, allocator, .limited(16 * 1024 * 1024));
    }
    defer for (sources) |source| allocator.free(source);

    while (arguments.next()) |diff_path| {
        const diff = try cwd.readFileAlloc(io, diff_path, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(diff);
        applyDiff(allocator, diff, &sources) catch |err| {
            std.debug.print("patch-quickjs: {s}: {s}\n", .{ diff_path, failure_detail orelse @errorName(err) });
            return 1;
        };
    }

    const c_index = 0;
    for (patches) |patch| {
        sources[c_index] = replaceCount(allocator, sources[c_index], patch.find, patch.replace, patch.count) catch |err| {
            std.debug.print("patch-quickjs: cannot apply \"{s}\": {s}\n", .{ patch.reason, switch (err) {
                error.NotFound => "its text is not in quickjs.c",
                error.Ambiguous => "its text occurs a different number of times",
                else => @errorName(err),
            } });
            return 1;
        };
    }

    try cwd.createDirPath(io, out_dir_path);
    var out_dir = try cwd.openDir(io, out_dir_path, .{});
    defer out_dir.close(io);
    for (patched_files, sources) |name, source| try out_dir.writeFile(io, .{ .sub_path = name, .data = source });
    return 0;
}

/// Why `applyDiff` failed, for the message; points into static text or the
/// diff, which outlive the message.
var failure_detail: ?[]const u8 = null;
var failure_buffer: [512]u8 = undefined;

const DiffError = error{ OutOfMemory, NotFound, Ambiguous, MalformedDiff, UnknownFile };

/// Replace `find` in `source` with `replace`; `find` must occur exactly
/// once. Frees `source` and returns the new text.
fn replaceOnce(allocator: std.mem.Allocator, source: []u8, find: []const u8, replace: []const u8) error{ OutOfMemory, NotFound, Ambiguous }![]u8 {
    const at = std.mem.find(u8, source, find) orelse return error.NotFound;
    if (std.mem.find(u8, source[at + find.len ..], find) != null) return error.Ambiguous;
    const patched = try std.mem.concat(allocator, u8, &.{ source[0..at], replace, source[at + find.len ..] });
    allocator.free(source);
    return patched;
}

/// Replace each of the `count` occurrences of `find` in `source`; any other
/// number of occurrences is an error. Frees `source` and returns the new
/// text.
fn replaceCount(allocator: std.mem.Allocator, source: []u8, find: []const u8, replace: []const u8, count: usize) error{ OutOfMemory, NotFound, Ambiguous }![]u8 {
    if (count == 1) return replaceOnce(allocator, source, find, replace);
    const found = std.mem.count(u8, source, find);
    if (found == 0) return error.NotFound;
    if (found != count) return error.Ambiguous;
    const patched = try std.mem.replaceOwned(u8, allocator, source, find, replace);
    allocator.free(source);
    return patched;
}

/// Apply a unified diff (`git diff` output). Text before the first
/// `diff --git` line is a description. Line numbers in hunk headers are
/// ignored; only the counts are used, to know where a hunk ends.
fn applyDiff(allocator: std.mem.Allocator, diff: []const u8, sources: *[patched_files.len][]u8) DiffError!void {
    var lines = std.mem.splitScalar(u8, diff, '\n');
    var file: ?usize = null;
    var hunk_number: usize = 0;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            const b_path = line[(std.mem.findLast(u8, line, " b/") orelse return error.MalformedDiff) + 3 ..];
            file = for (patched_files, 0..) |name, i| {
                if (std.mem.eql(u8, name, b_path)) break i;
            } else {
                failure_detail = std.fmt.bufPrint(&failure_buffer, "the diff changes {s}, which is not patched", .{b_path}) catch null;
                return error.UnknownFile;
            };
            hunk_number = 0;
            continue;
        }
        if (!std.mem.startsWith(u8, line, "@@ ")) continue;
        const index = file orelse return error.MalformedDiff;
        hunk_number += 1;
        var old_count: usize = 0;
        var new_count: usize = 0;
        try parseCounts(line, &old_count, &new_count);
        var old_text: std.ArrayList(u8) = .empty;
        defer old_text.deinit(allocator);
        var new_text: std.ArrayList(u8) = .empty;
        defer new_text.deinit(allocator);
        while (old_count > 0 or new_count > 0) {
            const body = lines.next() orelse return error.MalformedDiff;
            if (std.mem.startsWith(u8, body, "\\")) continue; // "\ No newline at end of file"
            const kind: u8 = if (body.len == 0) ' ' else body[0];
            const text = if (body.len == 0) "" else body[1..];
            switch (kind) {
                ' ' => {
                    if (old_count == 0 or new_count == 0) return error.MalformedDiff;
                    old_count -= 1;
                    new_count -= 1;
                    try appendLine(allocator, &old_text, text);
                    try appendLine(allocator, &new_text, text);
                },
                '-' => {
                    if (old_count == 0) return error.MalformedDiff;
                    old_count -= 1;
                    try appendLine(allocator, &old_text, text);
                },
                '+' => {
                    if (new_count == 0) return error.MalformedDiff;
                    new_count -= 1;
                    try appendLine(allocator, &new_text, text);
                },
                else => return error.MalformedDiff,
            }
        }
        sources[index] = replaceOnce(allocator, sources[index], old_text.items, new_text.items) catch |err| {
            failure_detail = std.fmt.bufPrint(&failure_buffer, "hunk {d} of {s} ({s}) does not apply: {s}", .{
                hunk_number, patched_files[index], line,
                switch (err) {
                    error.NotFound => "its text is not in the file",
                    error.Ambiguous => "its text occurs more than once",
                    error.OutOfMemory => "out of memory",
                },
            }) catch null;
            return err;
        };
    }
}

fn appendLine(allocator: std.mem.Allocator, list: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    try list.appendSlice(allocator, text);
    try list.append(allocator, '\n');
}

/// `@@ -start[,count] +start[,count] @@ ...`; a missing count is 1.
fn parseCounts(header: []const u8, old_count: *usize, new_count: *usize) error{MalformedDiff}!void {
    var fields = std.mem.tokenizeScalar(u8, header, ' ');
    _ = fields.next(); // @@
    old_count.* = try rangeCount(fields.next() orelse return error.MalformedDiff, '-');
    new_count.* = try rangeCount(fields.next() orelse return error.MalformedDiff, '+');
}

fn rangeCount(range: []const u8, sign: u8) error{MalformedDiff}!usize {
    if (range.len < 2 or range[0] != sign) return error.MalformedDiff;
    const comma = std.mem.findScalar(u8, range, ',') orelse return 1;
    return std.fmt.parseInt(usize, range[comma + 1 ..], 10) catch error.MalformedDiff;
}

fn usage() u8 {
    std.debug.print("usage: patch-quickjs <upstream-dir> <out-dir> [change.diff ...]\n", .{});
    return 2;
}

test "a diff's hunks apply once, by text, ignoring line numbers" {
    const allocator = std.testing.allocator;
    var sources: [patched_files.len][]u8 = undefined;
    sources[0] = try allocator.dupe(u8, "a\nb\nc\nd\n");
    sources[1] = try allocator.dupe(u8, "h\n");
    sources[2] = try allocator.dupe(u8, "x\nx\n");
    defer for (sources) |source| allocator.free(source);
    try applyDiff(allocator,
        \\A description.
        \\diff --git a/quickjs.c b/quickjs.c
        \\--- a/quickjs.c
        \\+++ b/quickjs.c
        \\@@ -90,3 +90,3 @@ fn
        \\ b
        \\-c
        \\+C
        \\ d
        \\diff --git a/quickjs.h b/quickjs.h
        \\@@ -1 +1,2 @@
        \\ h
        \\+i
        \\
    , &sources);
    try std.testing.expectEqualStrings("a\nb\nC\nd\n", sources[0]);
    try std.testing.expectEqualStrings("h\ni\n", sources[1]);
    try std.testing.expectError(error.Ambiguous, applyDiff(allocator, "diff --git a/quickjs-opcode.h b/quickjs-opcode.h\n@@ -1 +1 @@\n-x\n+y\n", &sources));
    try std.testing.expectError(error.UnknownFile, applyDiff(allocator, "diff --git a/api-test.c b/api-test.c\n", &sources));
}
