//! Entry point of `tagline-lns-join` (OCaml `bin/lns_join`). Rooted in src/
//! so it can import src/lib.

pub fn main(init: @import("std").process.Init) !u8 {
    // libuv writes with plain `write`: a closed connection must fail the
    // write, not end the process.
    @import("os").process.ignoreBrokenPipe();
    return @import("app/lns/join_main/main.zig").main(init);
}
