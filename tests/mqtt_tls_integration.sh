#!/bin/sh
set -eu

root_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
run_dir=$(mktemp -d "${TMPDIR:-/tmp}/tagline-mqtt-tls.XXXXXX")
server_pid=

cleanup() {
    if [ -n "$server_pid" ]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf "$run_dir"
}
trap cleanup EXIT INT TERM

http_port=${TAGLINE_TLS_TEST_HTTP_PORT:-19090}
mqtt_port=${TAGLINE_TLS_TEST_MQTT_PORT:-18893}
udp_port=${TAGLINE_TLS_TEST_UDP_PORT:-19168}

openssl req -x509 -newkey rsa:2048 \
    -keyout "$run_dir/server.key" \
    -out "$run_dir/server.crt" \
    -days 1 -nodes -subj '/CN=localhost' >/dev/null 2>&1

env \
    TAGLINE_ADMIN_USER=test-admin \
    TAGLINE_ADMIN_PASS=test-password \
    TAGLINE_HTTP_PORT="$http_port" \
    TAGLINE_MQTT_PORT="$mqtt_port" \
    TAGLINE_UDP_PORT="$udp_port" \
    TAGLINE_DB_PATH="$run_dir/tagline.db" \
    TAGLINE_FRONTEND_PATH="$root_dir/web" \
    TAGLINE_LOG_DIR="$run_dir/logs" \
    TAGLINE_TLS_CERT="$run_dir/server.crt" \
    TAGLINE_TLS_KEY="$run_dir/server.key" \
    "$root_dir/zig-out/bin/tagline" >"$run_dir/server.out" 2>&1 &
server_pid=$!

ready=false
for _ in $(seq 1 100); do
    if curl -fsS "http://127.0.0.1:$http_port/health" >/dev/null 2>&1; then
        ready=true
        break
    fi
    if ! kill -0 "$server_pid" 2>/dev/null; then
        cat "$run_dir/server.out" >&2
        exit 1
    fi
    sleep 0.1
done
[ "$ready" = true ]

# A real OpenSSL client must complete the encrypted MQTT-side handshake.
openssl s_client -brief \
    -connect "127.0.0.1:$mqtt_port" \
    -CAfile "$run_dir/server.crt" \
    -verify_return_error </dev/null 2>&1 | grep -q 'Verification: OK'

# A peer that closes before sending a ClientHello must release its TLS
# connection, while leaving the listener available for a later handshake.
nc -z 127.0.0.1 "$mqtt_port"
openssl s_client -brief \
    -connect "127.0.0.1:$mqtt_port" \
    -CAfile "$run_dir/server.crt" \
    -verify_return_error </dev/null 2>&1 | grep -q 'Verification: OK'

# HTTP remains plaintext and available with MQTT TLS enabled.
[ "$(curl -fsS -o /dev/null -w '%{http_code}' "http://127.0.0.1:$http_port/health")" = 200 ]

# Non-TLS bytes are rejected by the TLS listener without a plaintext response.
printf 'GET / HTTP/1.0\r\n\r\n' |
    timeout 4 nc -w 2 127.0.0.1 "$mqtt_port" >"$run_dir/plaintext.out" 2>&1
[ ! -s "$run_dir/plaintext.out" ]

kill "$server_pid"
wait "$server_pid" 2>/dev/null || true
server_pid=

# With neither TLS variable set, the MQTT listener remains plaintext.
env \
    TAGLINE_ADMIN_USER=test-admin \
    TAGLINE_ADMIN_PASS=test-password \
    TAGLINE_HTTP_PORT="$http_port" \
    TAGLINE_MQTT_PORT="$mqtt_port" \
    TAGLINE_UDP_PORT="$udp_port" \
    TAGLINE_DB_PATH="$run_dir/plaintext.db" \
    TAGLINE_FRONTEND_PATH="$root_dir/web" \
    TAGLINE_LOG_DIR="$run_dir/plaintext-logs" \
    "$root_dir/zig-out/bin/tagline" >"$run_dir/plaintext-server.out" 2>&1 &
server_pid=$!
ready=false
for _ in $(seq 1 100); do
    if curl -fsS "http://127.0.0.1:$http_port/health" >/dev/null 2>&1; then
        ready=true
        break
    fi
    if ! kill -0 "$server_pid" 2>/dev/null; then
        cat "$run_dir/plaintext-server.out" >&2
        exit 1
    fi
    sleep 0.1
done
[ "$ready" = true ]
nc -z 127.0.0.1 "$mqtt_port"
kill "$server_pid"
wait "$server_pid" 2>/dev/null || true
server_pid=

# Invalid certificate material fails before the application starts listeners.
set +e
env \
    TAGLINE_ADMIN_USER=test-admin \
    TAGLINE_ADMIN_PASS=test-password \
    TAGLINE_HTTP_PORT="$http_port" \
    TAGLINE_MQTT_PORT="$mqtt_port" \
    TAGLINE_UDP_PORT="$udp_port" \
    TAGLINE_DB_PATH="$run_dir/invalid.db" \
    TAGLINE_FRONTEND_PATH="$root_dir/web" \
    TAGLINE_LOG_DIR="$run_dir/invalid-logs" \
    TAGLINE_TLS_CERT="$run_dir/server.crt" \
    TAGLINE_TLS_KEY="$run_dir/missing.key" \
    "$root_dir/zig-out/bin/tagline" >"$run_dir/invalid.out" 2>&1
invalid_rc=$?
set -e
[ "$invalid_rc" -eq 0 ]
! curl -fsS "http://127.0.0.1:$http_port/health" >/dev/null 2>&1

# One-sided TLS configuration is rejected before listener creation as well.
set +e
env \
    TAGLINE_ADMIN_USER=test-admin \
    TAGLINE_ADMIN_PASS=test-password \
    TAGLINE_HTTP_PORT="$http_port" \
    TAGLINE_MQTT_PORT="$mqtt_port" \
    TAGLINE_UDP_PORT="$udp_port" \
    TAGLINE_DB_PATH="$run_dir/one-sided.db" \
    TAGLINE_FRONTEND_PATH="$root_dir/web" \
    TAGLINE_LOG_DIR="$run_dir/one-sided-logs" \
    TAGLINE_TLS_CERT="$run_dir/server.crt" \
    "$root_dir/zig-out/bin/tagline" >"$run_dir/one-sided.out" 2>&1
one_sided_rc=$?
set -e
[ "$one_sided_rc" -ne 0 ]
grep -q 'TlsCertificateAndKeyRequiredTogether' "$run_dir/one-sided.out"

# The opposite one-sided configuration is rejected too.
set +e
env \
    TAGLINE_ADMIN_USER=test-admin \
    TAGLINE_ADMIN_PASS=test-password \
    TAGLINE_HTTP_PORT="$http_port" \
    TAGLINE_MQTT_PORT="$mqtt_port" \
    TAGLINE_UDP_PORT="$udp_port" \
    TAGLINE_DB_PATH="$run_dir/key-only.db" \
    TAGLINE_FRONTEND_PATH="$root_dir/web" \
    TAGLINE_LOG_DIR="$run_dir/key-only-logs" \
    TAGLINE_TLS_KEY="$run_dir/server.key" \
    "$root_dir/zig-out/bin/tagline" >"$run_dir/key-only.out" 2>&1
key_only_rc=$?
set -e
[ "$key_only_rc" -ne 0 ]
grep -q 'TlsCertificateAndKeyRequiredTogether' "$run_dir/key-only.out"

printf '%s\n' 'mqtt TLS integration: PASS'
