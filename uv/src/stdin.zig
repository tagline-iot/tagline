//! Watch stdin on a libuv loop, for processes whose parent stops them by
//! closing it.

const uv = @import("root.zig");

/// Watches stdin for its end; see `start`.
pub const Watcher = struct {
    storage: uv.Stream.Storage = undefined,
    stream: ?uv.Stream = null,

    /// Calls `on_end(context)` once stdin ends or fails; the input itself is
    /// ignored. A regular file or /dev/null cannot be watched and fails:
    /// treat it as already closed. The watcher must not move; `close` it even
    /// after a failure.
    pub fn start(self: *Watcher, loop: uv.Loop, comptime T: type, context: *T, comptime on_end: fn (*T) void) error{Uv}!void {
        const stream = uv.Stream.openStdin(&self.storage, loop) catch return error.Uv;
        self.stream = stream;
        stream.setData(context);
        const Callbacks = struct {
            // The bytes are never read, so every watcher shares them.
            var scratch: [4096]u8 = undefined;

            fn alloc(_: uv.Stream) []u8 {
                return &scratch;
            }
            fn read(source: uv.Stream, result: uv.ReadResult) void {
                switch (result) {
                    .data => {},
                    .end, .failed => on_end(source.getData(T).?),
                }
            }
        };
        stream.readStart(Callbacks.alloc, Callbacks.read) catch return error.Uv;
    }

    /// Stops watching; `close` still releases the watcher.
    pub fn stop(self: *Watcher) void {
        if (self.stream) |stream| stream.readStop();
    }

    /// Closes stdin's handle; the loop releases it on a later turn.
    pub fn close(self: *Watcher) void {
        if (self.stream) |stream| stream.close(null);
        self.stream = null;
    }
};
