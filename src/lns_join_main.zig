//! Entry point of `tagline-lns-join` (OCaml `bin/lns_join`). Rooted in src/
//! so it can import src/lib.

pub fn main(init: @import("std").process.Init) !u8 {
    return @import("app/lns/join_main/main.zig").main(init);
}
