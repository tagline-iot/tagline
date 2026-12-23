# Local Basic Station setup

<!-- docs-nav:start -->
[Docs](README.md) · [All contents](CONTENTS.md)
<!-- docs-nav:end -->

`make tagline-lns-basic-station-run` starts the UDP and Basic Station listeners
and creates persistent development mTLS material under `output/tagline-lns/`.
This follows the OCaml `make lns-dev` certificate flow: a private development
CA signs a server certificate for the configured WSS hostname and a separate
gateway client certificate. The LNS trusts the CA and maps the gateway
certificate's SHA-256 fingerprint to its EUI.

To use the OCaml field-test URI, add a DNS mapping for `tagline.test` on the
gateway and run:

```sh
make tagline-lns-basic-station-run \
  TAGLINE_LNS_STATION_PUBLIC_URI=wss://tagline.test:8443
```

For `tagline.test`, upload these generated files to the gateway:

| Basic Station field | Generated file |
| --- | --- |
| LNS URI (`tc.uri`) | `wss://tagline.test:8443` |
| TLS CA certificate (`tc.trust`) | `output/tagline-lns/tc.trust.crt` |
| TLS client certificate (`tc.crt`) | `output/tagline-lns/tc.crt` |
| TLS client key (`tc.key`) | `output/tagline-lns/tc.key` |

The generated gateway EUI defaults to `a84041ffff24a4b8`. Set
`TAGLINE_LNS_STATION_GATEWAY_EUI` to the gateway's actual EUI before the first
run to issue a matching client identity. The certificate and key are reused on
later starts. Set `TAGLINE_LNS_STATION_REGENERATE_MTLS=1` to replace the CA and
all certificates and keys; upload the newly generated files again.

For another hostname, pass it in `TAGLINE_LNS_STATION_PUBLIC_URI`. The server
certificate is reissued when its SAN does not match that hostname. The gateway
must resolve the hostname and trust `tc.trust.crt`. The development CA and keys
are for local testing only.
