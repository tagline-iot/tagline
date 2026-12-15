#!/usr/bin/env bash
# Checks the linear pipeline example (functions/examples/pipeline/) on a
# running server with curl: a run goes start -> price -> finish and stores
# the priced order; bad input is refused at the entry. Deploy it first:
#
#   functions/examples/deploy.sh pipeline
#   functions/examples/pipeline-smoke.sh [--tenant <t>]
#
# The server is $TAGLINE_URL (default http://127.0.0.1:9080), with the admin
# login $TAGLINE_ADMIN_USER / $TAGLINE_ADMIN_PASS (default admin / admin).
# Prints each check and exits non-zero at the first that fails.
set -euo pipefail

tenant=acme
while (($#)); do
    case "$1" in
    --tenant) tenant=${2:?--tenant needs a value}; shift 2 ;;
    *) echo "usage: $0 [--tenant <t>]" >&2; exit 2 ;;
    esac
done
base=${TAGLINE_URL:-http://127.0.0.1:9080}
auth="${TAGLINE_ADMIN_USER:-admin}:${TAGLINE_ADMIN_PASS:-admin}"

pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
# call <method> <path> [body]: sets $status and $body.
call() {
    local out
    out=$(curl -sS -u "$auth" -X "$1" "$base$2" ${3:+-d "$3"} -w '\n%{http_code}')
    status=${out##*$'\n'}
    body=${out%$'\n'*}
}

order="smoke-$(date +%s%N)"
call POST "/fn/$tenant/pipeline-start" "{\"orderId\":\"$order\",\"items\":[{\"sku\":\"a\",\"qty\":2,\"price\":5},{\"sku\":\"b\",\"qty\":1,\"price\":10}]}"
[[ $status == 202 ]] || fail "start: status $status, expected 202: $body"
run=$(jq -r .runId <<<"$body")
pass "start: accepted as run $run"

# The steps run from the outbox, one after another.
for _ in $(seq 50); do
    call GET "/api/data/$tenant/pipeline_runs/$run"
    [[ $status == 200 ]] && jq -e '.data.status == "done"' <<<"$body" >/dev/null && break
    sleep 0.1
done
jq -e '.data.status == "done"' <<<"$body" >/dev/null || fail "run $run did not finish: $body"
jq -e '.data.pricing == {"subtotal": 20, "tax": 4, "total": 24}' <<<"$body" >/dev/null || fail "run pricing: $body"
pass "run: validated -> priced -> done, with the price step's output"

call GET "/api/data/$tenant/orders/$order"
[[ $status == 200 ]] || fail "order $order: status $status: $body"
jq -e --arg run "$run" '.data.total == 24 and .data.runId == $run and (.data.items | length) == 2' <<<"$body" >/dev/null || fail "order: $body"
pass "finish: the order is stored with its total and run"

call POST "/fn/$tenant/pipeline-start" '{"orderId":"x","items":[]}'
[[ $status == 400 ]] || fail "bad input: status $status, expected 400: $body"
pass "start: bad input is refused before any step runs"
