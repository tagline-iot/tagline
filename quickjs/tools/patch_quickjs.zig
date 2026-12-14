//! Build tool: applies this package's changes to the vendored quickjs-ng
//! `quickjs.c` and writes the patched copy that the build compiles.
//!
//!     patch-quickjs <quickjs.c> <out.c>
//!
//! Each patch replaces one exact piece of text. The text must occur exactly
//! once, so an engine upgrade that moves or changes it fails the build
//! here, rather than silently dropping the change. Remove a patch when
//! upstream carries it.

const std = @import("std");

const Patch = struct {
    /// Why the patch exists; printed when it no longer applies.
    reason: []const u8,
    find: []const u8,
    replace: []const u8,
};

/// ADR-0012 Errors: quickjs-ng (0.11 through 0.18) records source positions only at
/// expression statements, calls, binary operators and `throw`. An error
/// raised by `return x.a.b`, `const v = o[k].f` or a property read inside
/// an expression is reported at the previous recorded position, often the
/// function's first line. These record the position of property reads and
/// of `return` expressions. OP_source_loc is a pseudo-op: it becomes a line
/// table entry and adds no instruction, and the peephole optimizer skips it.
const patches = [_]Patch{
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
};

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.gpa;
    const io = init.io;
    var arguments = std.process.Args.Iterator.init(init.minimal.args);
    _ = arguments.next();
    const in_path = arguments.next() orelse return usage();
    const out_path = arguments.next() orelse return usage();

    var source = try std.Io.Dir.cwd().readFileAlloc(io, in_path, allocator, .limited(16 * 1024 * 1024));
    defer allocator.free(source);
    for (patches) |patch| {
        const at = std.mem.find(u8, source, patch.find) orelse {
            std.debug.print("patch-quickjs: cannot apply \"{s}\": its text is not in {s}\n", .{ patch.reason, in_path });
            return 1;
        };
        if (std.mem.find(u8, source[at + patch.find.len ..], patch.find) != null) {
            std.debug.print("patch-quickjs: cannot apply \"{s}\": its text occurs more than once\n", .{patch.reason});
            return 1;
        }
        const patched = try std.mem.concat(allocator, u8, &.{ source[0..at], patch.replace, source[at + patch.find.len ..] });
        allocator.free(source);
        source = patched;
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = source });
    return 0;
}

fn usage() u8 {
    std.debug.print("usage: patch-quickjs <quickjs.c> <out.c>\n", .{});
    return 2;
}
