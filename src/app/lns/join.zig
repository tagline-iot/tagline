//! Private join service: credentials, LoRaWAN joins and Join-Accept
//! handoffs (OCaml `lib/lns_join`). The schema stays private to the
//! library; `Service.idl` is the generated JoinService contract.

pub const Commissioning = @import("join/commissioning.zig");
pub const Service = @import("join/service.zig");
pub const Join = Service.idl;

// PORT STATUS
// source: lib/lns_join (library root)
// todos: 0    confidence: medium
