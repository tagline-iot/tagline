# LoRaWAN codec and cryptography

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)
<!-- docs-nav:end -->

The pure protocol boundary is implemented in the `lorawan` package (`lorawan/src`). Codec parsers
borrow their input for the duration of the returned value; builders write only
to caller-provided output after validating the complete request. Crypto
functions copy no key or input pointer into persistent state.

The package implements the frozen LoRaWAN 1.0.4 profile: little-endian wire
integers, reversed EUI hex conversion, data and join frame structure, AES-128
CMAC, 1.0.x session keys, MICs, FRMPayload crypt, and Join-Accept seal/open.
MIC verification uses an XOR-accumulating constant-time equality check.

Frame counters, regional policy, transport, storage, actors, and root-key
process isolation are deliberately owned by later application slices.
