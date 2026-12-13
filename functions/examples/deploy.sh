#!/usr/bin/env bash
# Deploys every example to one tenant. See docs/guides/test-functions-workers-and-streams.md.
#
#   TAGLINE_URL=http://127.0.0.1:9080 TAGLINE_ADMIN_USER=admin TAGLINE_ADMIN_PASS=admin \
#     functions/examples/deploy.sh [tenant] [mqtt-url]
#
# mqtt-url defaults to mqtt://127.0.0.1:1884 (the server itself listens on 1883);
# pass "none" to skip the MQTT worker.
set -euo pipefail

tenant=${1:-acme}
mqtt=${2:-mqtt://127.0.0.1:1884}
here=$(cd "$(dirname "$0")" && pwd)
fn=${TAGLINE_FN:-$here/../zig-out/bin/tagline-fn}
export TAGLINE_URL=${TAGLINE_URL:-http://127.0.0.1:9080}

step() { printf '\n==> %s\n' "$*"; }

step "HTTP lambda: hello"
"$fn" deploy "$tenant" hello "$here/hello.js" --http --kv rw

step "HTTP lambda that writes documents: orders"
"$fn" deploy "$tenant" orders "$here/orders.js" --http --documents orders=rw

step "Document trigger on every orders change: order-audit"
"$fn" deploy "$tenant" order-audit "$here/order-audit.js" \
    --on orders:create,update,delete --documents audit=w --publish stream:orders

step "Document trigger on one document (settings/global, updates only): settings-watch"
"$fn" deploy "$tenant" settings-watch "$here/settings-watch.js" --on settings/global:update --kv rw

step "Schedule trigger every 5 s: heartbeat"
"$fn" deploy "$tenant" heartbeat "$here/heartbeat.js" --every 5 --kv rw --publish stream:metrics

if [[ "$mqtt" != none ]]; then
    step "MQTT worker on sensors/+/telemetry: ingest"
    "$fn" worker deploy "$tenant" ingest "$here/ingest.js" \
        --source "$mqtt" --topic 'sensors/+/telemetry' --batch 10 --max-wait-ms 200 \
        --documents readings=w --publish stream:metrics
fi

step "Cron worker every minute: report"
"$fn" worker deploy "$tenant" report "$here/report.js" --cron '* * * * *' \
    --documents readings=r --documents reports=w

step "Stream trigger for WebSocket messages on chat: chat"
"$fn" deploy "$tenant" chat "$here/chat.js" \
    --on-stream chat:message,connect,disconnect --publish stream:chat

step "Deployed"
"$fn" list "$tenant"
"$fn" worker list "$tenant"
