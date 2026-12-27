# lorawan

The LoRaWAN protocol code of tagline. It turns bytes into messages and back,
and does the cryptography; it opens no sockets and stores nothing.

```sh
cd lorawan
zig build test
```

The `lorawan` module exports:

- `codec`: PHYPayload frames and MAC commands;
- `crypto`: session keys, MICs, payload encryption, Join-Accept, ping slots;
- `region`: EU868 parameters and time on air;
- `gateway_core`: uplinks and downlinks, whichever protocol a gateway speaks;
- `basic_station`: LoRa Basics Station messages;
- `gwmp`, `gwmp_json`, `udp_uplink`: Semtech UDP datagrams;
- `udp_session`, `gateway_snapshot`: the table of connected UDP gateways, and
  its text form for handing it to another process.

The UDP socket is in the application (`src/lib/gwmp/udp_listener.zig`), and so
is the network server (`src/app/lns`). The package depends only on `compat`.
