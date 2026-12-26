//! Watch stdin on a libuv loop, for processes whose parent stops them by
//! closing it.

const c = @import("uv_c");

fn alloc(_: [*c]c.uv_handle_t, _: usize, buf: [*c]c.uv_buf_t) callconv(.c) void {
    // The bytes are never read, so every watcher shares them.
    const Scratch = struct {
        var bytes: [4096]u8 = undefined;
    };
    buf.*.base = &Scratch.bytes;
    buf.*.len = Scratch.bytes.len;
}

/// Read stdin into `tty` or `pipe`, whichever it is, and call `on_read` with
/// `data` on the handle. `stream` is set once a handle is open, which the
/// caller then closes even if this fails. A regular file or /dev/null cannot
/// be watched and fails: treat it as already closed.
pub fn watch(
    loop: *c.uv_loop_t,
    tty: *c.uv_tty_t,
    pipe: *c.uv_pipe_t,
    data: *anyopaque,
    on_read: *const fn ([*c]c.uv_stream_t, isize, [*c]const c.uv_buf_t) callconv(.c) void,
    stream: *?*c.uv_stream_t,
) error{Uv}!void {
    const opened: *c.uv_stream_t = switch (c.uv_guess_handle(0)) {
        c.UV_TTY => blk: {
            if (c.uv_tty_init(loop, tty, 0, 1) != 0) return error.Uv;
            break :blk @ptrCast(tty);
        },
        c.UV_NAMED_PIPE => blk: {
            if (c.uv_pipe_init(loop, pipe, 0) != 0) return error.Uv;
            if (c.uv_pipe_open(pipe, 0) != 0) {
                c.uv_close(@ptrCast(pipe), null);
                return error.Uv;
            }
            break :blk @ptrCast(pipe);
        },
        else => return error.Uv,
    };
    opened.data = data;
    stream.* = opened;
    if (c.uv_read_start(opened, alloc, on_read) != 0) return error.Uv;
}
