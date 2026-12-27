# compat

Small helpers that the application and the `lorawan` package share. Most of
them reproduce how the OCaml code that tagline was ported from formats and
parses text.

```sh
cd compat
zig build test
```

The `compat` module exports:

- `Result(T, E)`: a result whose error carries data;
- `yojson`, `ocaml_fmt`, `ocaml_parse`: JSON, number and string text exactly
  as the original wrote and accepted it;
- `equal`, `buffer`, `message`, `filename`, `ipaddr`: structural equality,
  byte buffers, bounded messages, file names and IP addresses.

The package has no dependencies and does no I/O.
