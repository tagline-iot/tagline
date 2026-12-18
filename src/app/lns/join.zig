//! Private join service: credentials, LoRaWAN joins and Join-Accept
//! handoffs (OCaml `lib/lns_join`). The schema stays private to the
//! library; `Service.idl` is the generated JoinService contract.

pub const Commissioning = @import("join/commissioning.zig");
pub const Service = @import("join/service.zig");
pub const Join = Service.idl;

test "lns_join: the service dispatcher compiles" {
    // service_test needs the tier 6 join executable; until then this
    // forces semantic analysis of every handler and its generated glue.
    @import("std").testing.refAllDecls(Service);
    @import("std").testing.refAllDecls(Service.Dispatcher);
}

// PORT STATUS
// source: lib/lns_join (library root)
// todos: 0    confidence: medium
