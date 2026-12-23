#!/usr/bin/env bash
set -euo pipefail

state_dir="${TAGLINE_LNS_DIR:?TAGLINE_LNS_DIR is required}"
public_uri="${TAGLINE_LNS_STATION_PUBLIC_URI:?TAGLINE_LNS_STATION_PUBLIC_URI is required}"
gateway_eui="${TAGLINE_LNS_STATION_GATEWAY_EUI:-a84041ffff24a4b8}"

ca_cert="$state_dir/station-dev-ca.pem"
ca_key="$state_dir/station-dev-ca-key.pem"
server_cert="${TAGLINE_LNS_STATION_TLS_CERT:-$state_dir/station-cert.pem}"
server_key="${TAGLINE_LNS_STATION_TLS_KEY:-$state_dir/station-key.pem}"
client_cert="$state_dir/tc.crt"
client_key="$state_dir/tc.key"
trust_cert="$state_dir/tc.trust.crt"
client_map="$state_dir/station-client-map"

[[ "$gateway_eui" =~ ^[[:xdigit:]]{16}$ ]] || {
  echo "TAGLINE_LNS_STATION_GATEWAY_EUI must be 16 hexadecimal digits." >&2
  exit 1
}
uri_info="$(python3 - "$public_uri" <<'PY'
import ipaddress
import sys
from urllib.parse import urlparse
uri = urlparse(sys.argv[1])
if uri.scheme != "wss" or not uri.hostname:
    raise SystemExit(1)
host = uri.hostname
try:
    ipaddress.ip_address(host)
except ValueError:
    print(host)
    print(f"DNS:{host}" + (",IP:127.0.0.1" if host == "localhost" else ""))
    print("-checkhost")
else:
    print(host)
    print(f"IP:{host}")
    print("-checkip")
PY
)" || {
  echo "TAGLINE_LNS_STATION_PUBLIC_URI must be a WSS URI with a hostname." >&2
  exit 1
}
mapfile -t uri_parts <<< "$uri_info"
host="${uri_parts[0]}"
san="${uri_parts[1]}"
host_check="${uri_parts[2]}"

mkdir -p "$state_dir"
umask 077

cert_matches_key() {
  local cert="$1" key="$2"
  [[ -s "$cert" && -s "$key" ]] || return 1
  [[ "$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null)" == \
     "$(openssl pkey -in "$key" -pubout 2>/dev/null)" ]]
}

cert_reusable() {
  local cert="$1" key="$2"
  cert_matches_key "$cert" "$key" || return 1
  openssl verify -CAfile "$ca_cert" "$cert" >/dev/null 2>&1 || return 1
  openssl x509 -in "$cert" -noout -checkend 86400 >/dev/null 2>&1
}

if [[ "${TAGLINE_LNS_STATION_REGENERATE_MTLS:-0}" == 1 ]]; then
  rm -f "$ca_cert" "$ca_key" "$server_cert" "$server_key" \
    "$client_cert" "$client_key" "$trust_cert" "$client_map" \
    "$state_dir/station-dev-ca.srl"
fi

if [[ ! -s "$ca_cert" || ! -s "$ca_key" ]]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj "/CN=Tagline development Station CA" -days 3650 \
    -addext 'basicConstraints=critical,CA:TRUE' \
    -addext 'keyUsage=critical,keyCertSign,cRLSign' \
    -keyout "$ca_key" -out "$ca_cert" >/dev/null 2>&1
fi
cp "$ca_cert" "$trust_cert"

if [[ "${TAGLINE_LNS_STATION_REGENERATE_LEAF:-0}" == 1 ]] || ! cert_reusable "$server_cert" "$server_key" || \
  ! openssl x509 -in "$server_cert" -noout "$host_check" "$host" >/dev/null 2>&1; then
  csr="$state_dir/station-server.csr"
  ext="$state_dir/station-server.ext"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj "/CN=$host" -keyout "$server_key" -out "$csr" >/dev/null 2>&1
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\nkeyUsage=digitalSignature,keyAgreement\n' "$san" > "$ext"
  openssl x509 -req -in "$csr" -CA "$ca_cert" -CAkey "$ca_key" \
    -CAcreateserial -days 825 -sha256 -extfile "$ext" -out "$server_cert" >/dev/null 2>&1
  rm -f "$csr" "$ext"
fi

if [[ "${TAGLINE_LNS_STATION_REGENERATE_LEAF:-0}" == 1 ]] || ! cert_reusable "$client_cert" "$client_key" || \
  [[ "$(openssl x509 -in "$client_cert" -noout -subject 2>/dev/null)" != *"CN=$gateway_eui"* ]]; then
  csr="$state_dir/station-client.csr"
  ext="$state_dir/station-client.ext"
  pkcs8="$state_dir/tc-key-pkcs8.pem"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -subj "/CN=$gateway_eui" -keyout "$pkcs8" -out "$csr" >/dev/null 2>&1
  openssl pkey -in "$pkcs8" -traditional -out "$client_key" >/dev/null 2>&1
  printf 'extendedKeyUsage=clientAuth\nkeyUsage=digitalSignature\nsubjectAltName=URI:urn:tagline:gateway:%s\n' "$gateway_eui" > "$ext"
  openssl x509 -req -in "$csr" -CA "$ca_cert" -CAkey "$ca_key" \
    -CAcreateserial -days 825 -sha256 -extfile "$ext" -out "$client_cert" >/dev/null 2>&1
  rm -f "$csr" "$ext" "$pkcs8"
fi

fingerprint="$(openssl x509 -in "$client_cert" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g' | tr '[:upper:]' '[:lower:]')"
map_tmp="$state_dir/station-client-map.tmp"
if [[ -s "$client_map" ]]; then
  awk -v eui="$gateway_eui" 'tolower($2) != tolower(eui) { print }' "$client_map" > "$map_tmp"
else
  : > "$map_tmp"
fi
printf '%s %s\n' "$fingerprint" "$gateway_eui" >> "$map_tmp"
mv "$map_tmp" "$client_map"
chmod 0600 "$ca_key" "$server_key" "$client_key" "$client_map"
chmod 0600 "$ca_cert" "$server_cert" "$client_cert" "$trust_cert"

printf 'Station URI: %s\n' "$public_uri"
printf 'Gateway EUI: %s\nTrust CA: %s\nGateway client certificate: %s\nGateway private key: %s\n' \
  "$gateway_eui" "$trust_cert" "$client_cert" "$client_key"
