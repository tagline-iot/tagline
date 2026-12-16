#!/usr/bin/env bash
# Checks the order-flow workflow example (functions/examples/order-flow/) on
# a running server with curl: an order is confirmed; a busy warehouse is
# retried; an out-of-stock order and a large one go to review; a malformed
# one fails the run; posting an order again starts nothing new. Deploy it
# first:
#
#   functions/examples/deploy.sh order-flow
#   functions/examples/order-flow-smoke.sh [--tenant <t>]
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

stamp=$(date +%s%N)
# order <name> <items-json>: start a run for a new order; sets $order, $run.
order() {
    order="smoke-$1-$stamp"
    call POST "/fn/$tenant/order-flow-start" "{\"orderId\":\"$order\",\"items\":$2}"
    [[ $status == 202 ]] || fail "$1: start answered $status, expected 202: $body"
    run=$(jq -r .runId <<<"$body")
}
# ended: wait for $run to end (steps run from the outbox; the relay finds a
# delayed retry on its scan, about every second); sets $body to the run.
ended() {
    for _ in $(seq 100); do
        call GET "/api/workflows/$tenant/order-flow/runs/$run"
        [[ $status == 200 ]] && jq -e '.status != "running"' <<<"$body" >/dev/null && return
        sleep 0.1
    done
    fail "run $run did not end: $body"
}
# states: the run's history as "state:status ...".
states() { jq -r '[.history[] | "\(.state):\(.status)"] | join(" ")' <<<"$body"; }

order confirmed '[{"sku":"a","qty":2,"price":5},{"sku":"b","qty":1,"price":10}]'
ended
jq -e '.status == "succeeded" and .output == {"orderId": "'"$order"'", "status": "confirmed", "total": 24}' <<<"$body" >/dev/null || fail "confirmed: $body"
[[ $(states) == "validate:succeeded price:succeeded route:succeeded reserve:succeeded confirmed:succeeded store:succeeded" ]] || fail "confirmed history: $(states)"
call GET "/api/data/$tenant/order_flow_orders/$order"
jq -e --arg run "$run" '.data.status == "confirmed" and .data.total == 24 and .data.runId == $run' <<<"$body" >/dev/null || fail "stored order: $body"
pass "confirmed: validate -> price -> route -> reserve -> store, the order saved with its total"

call POST "/fn/$tenant/order-flow-start" "{\"orderId\":\"$order\",\"items\":[]}"
[[ $status == 202 ]] || fail "again: start answered $status, expected 202: $body"
jq -e --arg run "$run" '.runId == $run' <<<"$body" >/dev/null || fail "again: another run: $body"
call GET "/api/workflows/$tenant/order-flow/runs/$run"
jq -e '.status == "succeeded" and (.input.items | length) == 2' <<<"$body" >/dev/null || fail "again changed the run: $body"
pass "again: the same order starts nothing new"

order flaky '[{"sku":"flaky","qty":1,"price":10}]'
ended
jq -e '.status == "succeeded" and .output.status == "confirmed"' <<<"$body" >/dev/null || fail "flaky: $body"
jq -e '[.history[] | select(.state == "reserve") | [.attempt, .status, .error]] == [[1, "failed", "busy"], [2, "succeeded", null]]' <<<"$body" >/dev/null ||
    fail "flaky retry: $(states)"
pass "retry: a busy warehouse is tried again, and the order is confirmed"

order none '[{"sku":"none","qty":1,"price":10}]'
ended
jq -e '.status == "succeeded" and .output.status == "review"' <<<"$body" >/dev/null || fail "out of stock: $body"
call GET "/api/data/$tenant/order_flow_orders/$order"
jq -e '.data.status == "review" and .data.problem.error == "out-of-stock"' <<<"$body" >/dev/null || fail "out of stock order: $body"
pass "catch: an out-of-stock order goes to review, with the error kept"

order large '[{"sku":"a","qty":100,"price":20}]'
ended
jq -e '.output.status == "review" and ([.history[].state] | index("reserve") == null)' <<<"$body" >/dev/null || fail "large: $(states)"
pass "choice: an order over 1000 goes to review without a reservation"

order empty '[]'
ended
jq -e '.status == "failed" and .error == "invalid-order"' <<<"$body" >/dev/null || fail "malformed: $body"
[[ $(states) == "validate:failed rejected:failed" ]] || fail "malformed history: $(states)"
pass "fail: a malformed order fails the run with invalid-order"

call POST "/fn/$tenant/order-flow-start" '{"orderId":"no spaces","items":[]}'
[[ $status == 400 ]] || fail "bad orderId: status $status, expected 400: $body"
pass "entry: an orderId that cannot name a run is refused"
