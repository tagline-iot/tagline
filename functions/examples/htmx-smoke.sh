#!/usr/bin/env bash
# Checks the htmx example (board.js) on a running server with curl, the way
# htmx would call it (ADR-0010). Deploy it first:
#
#   functions/examples/deploy.sh board
#   functions/examples/htmx-smoke.sh [--tenant <t>]
#
# The server is $TAGLINE_URL (default http://127.0.0.1:8080). Prints each
# check and exits non-zero at the first that fails. It removes every card.
set -euo pipefail

tenant=acme
while (($#)); do
    case "$1" in
    --tenant) tenant=${2:?--tenant needs a value}; shift 2 ;;
    *) echo "usage: $0 [--tenant <t>]" >&2; exit 2 ;;
    esac
done
base=${TAGLINE_URL:-http://127.0.0.1:8080}
board="$base/fn/$tenant/board"
work=$(mktemp -d)
trap 'kill "${sse_pid:-}" 2>/dev/null || true; rm -rf "$work"' EXIT
jar="$work/cookies"

pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
# request <name> <curl args...>: writes $work/<name>.headers and .body, prints the status.
request() {
    local name=$1; shift
    curl -sS -b "$jar" -c "$jar" -D "$work/$name.headers" -o "$work/$name.body" -w '%{http_code}' "$@"
}
header() { grep -i "^$2:" "$work/$1.headers" | head -1 | cut -d' ' -f2- | tr -d '\r'; }
expect_status() { [[ $2 == "$3" ]] || fail "$1: status $2, expected $3: $(head -c 300 "$work/$1.body")"; }
expect_body() { grep -qF -- "$2" "$work/$1.body" || fail "$1: body lacks $2: $(head -c 300 "$work/$1.body")"; }

status=$(request page "$board/")
expect_status page "$status" 200
expect_body page "/_tagline/htmx/"
expect_body page 'id="errors"'
token=$(grep -o 'X-CSRF-Token&quot;:&quot;[^&]*' "$work/page.body" | sed 's/.*&quot;//')
stream=$(grep -o 'sse-connect="[^"]*"' "$work/page.body" | sed 's/sse-connect="//; s/"$//; s/&amp;/\&/g')
[[ -n $token && -n $stream ]] || fail "page: no CSRF token or stream URL"
pass "page loads htmx, carries a CSRF token and a stream URL"

status=$(request fragment -H 'HX-Request: true' "$board/")
expect_status fragment "$status" 200
[[ $(head -c 15 "$work/fragment.body") == '<ul id="cards" ' ]] || fail "fragment: not the list alone"
[[ $(header fragment vary) == *HX-Request* ]] || fail "fragment: no Vary: HX-Request"
pass "htmx requests get the fragment, with Vary: HX-Request"

htmx=(-H 'HX-Request: true' -H 'Sec-Fetch-Site: same-origin')
status=$(request no-token "${htmx[@]}" --data-urlencode 'text=x' "$board/cards")
expect_status no-token "$status" 403
[[ $(header no-token hx-retarget) == '#errors' ]] || fail "no-token: not retargeted to #errors"
pass "a post without the CSRF token is refused (403), shown in #errors"

status=$(request cross-site -H 'HX-Request: true' -H 'Sec-Fetch-Site: cross-site' -H "X-CSRF-Token: $token" --data-urlencode 'text=x' "$board/cards")
expect_status cross-site "$status" 403
pass "a cross-site post is refused even with the token"

curl -sS -N "$base$stream&replay=0" >"$work/stream" &
sse_pid=$!
sleep 0.5

status=$(request add "${htmx[@]}" -H "X-CSRF-Token: $token" --data-urlencode 'text=Milk <&> eggs' "$board/cards")
expect_status add "$status" 200
expect_body add '<form '
[[ $(header add hx-trigger) == cards-changed ]] || fail "add: no HX-Trigger: cards-changed"
pass "adding a card answers a fresh form and triggers cards-changed"

for _ in $(seq 20); do grep -q 'Milk &lt;&amp;&gt; eggs' "$work/stream" && break; sleep 0.2; done
grep -q $'^event: card$' "$work/stream" || fail "stream: no card event: $(cat "$work/stream")"
grep -q 'data: <li id="card-.*">Milk &lt;&amp;&gt; eggs' "$work/stream" || fail "stream: card not escaped HTML: $(cat "$work/stream")"
pass "the new card reaches the stream as escaped HTML"

status=$(request invalid "${htmx[@]}" -H "X-CSRF-Token: $token" --data-urlencode 'text= ' "$board/cards")
expect_status invalid "$status" 422
expect_body invalid 'class="error"'
[[ -z $(header invalid hx-retarget) ]] || fail "invalid: a 422 should keep htmx's target"
pass "an empty card re-renders the form with its message (422)"

status=$(request count -H 'HX-Request: true' "$board/count")
expect_status count "$status" 200
pass "count: $(cat "$work/count.body")"

status=$(request clear "${htmx[@]}" -H "X-CSRF-Token: $token" -X POST "$board/clear")
expect_status clear "$status" 200
[[ $(header clear hx-location) == "/fn/$tenant/board/" ]] || fail "clear: HX-Location is '$(header clear hx-location)'"
pass "redirects of htmx requests become HX-Location"

status=$(request missing -H 'HX-Request: true' "$board/nope")
expect_status missing "$status" 404
expect_body missing '<p class="error">'
pass "unknown paths answer an error fragment"

echo "all checks passed"
