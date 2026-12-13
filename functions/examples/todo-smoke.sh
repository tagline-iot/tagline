#!/usr/bin/env bash
# Checks the todo example (todo.js) on a running server with curl: sign-in,
# the read and write roles, CSRF, and the htmx fragments. Deploy it first with
# known passwords:
#
#   export TODO_ALICE_PASSWORD=... TODO_BOB_PASSWORD=...
#   functions/examples/deploy.sh todo
#   functions/examples/todo-smoke.sh [--tenant <t>]
#
# The server is $TAGLINE_URL (default http://127.0.0.1:8080). Prints each
# check and exits non-zero at the first that fails. It removes the todo it
# adds, and other todos that are done.
set -euo pipefail

tenant=acme
while (($#)); do
    case "$1" in
    --tenant) tenant=${2:?--tenant needs a value}; shift 2 ;;
    *) echo "usage: $0 [--tenant <t>]" >&2; exit 2 ;;
    esac
done
: "${TODO_ALICE_PASSWORD:?set TODO_ALICE_PASSWORD (and TODO_BOB_PASSWORD) as deployed}"
: "${TODO_BOB_PASSWORD:?set TODO_BOB_PASSWORD as deployed}"
base=${TAGLINE_URL:-http://127.0.0.1:8080}
app="$base/fn/$tenant/todos"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
jar="$work/alice"

pass() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
# request <name> <curl args...>: uses the cookie jar $jar, writes
# $work/<name>.headers and .body, prints the status.
request() {
    local name=$1; shift
    curl -sS -b "$jar" -c "$jar" -D "$work/$name.headers" -o "$work/$name.body" -w '%{http_code}' "$@"
}
header() { grep -i "^$2:" "$work/$1.headers" | head -1 | cut -d' ' -f2- | tr -d '\r'; }
expect_status() { [[ $2 == "$3" ]] || fail "$1: status $2, expected $3: $(head -c 300 "$work/$1.body")"; }
expect_body() { grep -qF -- "$2" "$work/$1.body" || fail "$1: body lacks $2: $(head -c 300 "$work/$1.body")"; }
expect_no_body() { ! grep -qF -- "$2" "$work/$1.body" || fail "$1: body has $2"; }
# The CSRF token of a page: the hidden _csrf field.
token_of() { grep -o 'name="_csrf" value="[^"]*"' "$work/$1.body" | head -1 | sed 's/.*value="//; s/"$//'; }
# sign_in <user> <password>: a fresh jar, signed in; sets $token.
sign_in() {
    rm -f "$jar"
    request login-page "$app/login" >/dev/null
    token=$(token_of login-page)
    local status
    status=$(request login-post --data-urlencode "_csrf=$token" --data-urlencode "name=$1" --data-urlencode "password=$2" "$app/login")
    expect_status login-post "$status" 303
    [[ $(header login-post location) == "/fn/$tenant/todos/" ]] || fail "sign-in redirects to $(header login-post location)"
    request home "$app/" >/dev/null
    token=$(token_of home)
    [[ -n $token ]] || fail "no CSRF token on the page"
}
hx() { local name=$1; shift; request "$name" -H 'HX-Request: true' -H "X-CSRF-Token: $token" "$@"; }

# Signed out.
status=$(request signed-out "$app/")
expect_status signed-out "$status" 302
[[ $(header signed-out location) == "/fn/$tenant/todos/login" ]] || fail "signed-out redirect: $(header signed-out location)"
status=$(request signed-out-hx -H 'HX-Request: true' "$app/")
[[ $(header signed-out-hx hx-redirect) == "/fn/$tenant/todos/login" ]] || fail "htmx signed-out: no HX-Redirect"
pass "signed out: / redirects to the sign-in page (HX-Redirect for htmx)"

status=$(request login-page "$app/login")
expect_status login-page "$status" 200
expect_body login-page "/static/$tenant/todo/todo.css"
status=$(curl -sS -o /dev/null -w '%{http_code}' "$base/static/$tenant/todo/todo.css")
[[ $status == 200 ]] || fail "stylesheet: status $status"
pass "the sign-in page links its stylesheet, a static asset"

token=$(token_of login-page)
status=$(request bad-login --data-urlencode "_csrf=$token" --data-urlencode "name=alice" --data-urlencode "password=wrong" "$app/login")
expect_status bad-login "$status" 422
expect_body bad-login "Wrong name or password."
status=$(request ghost-login --data-urlencode "_csrf=$token" --data-urlencode "name=mallory" --data-urlencode "password=x" "$app/login")
expect_status ghost-login "$status" 422
status=$(request no-csrf-login --data-urlencode "name=alice" --data-urlencode "password=$TODO_ALICE_PASSWORD" "$app/login")
expect_status no-csrf-login "$status" 403
pass "a wrong password, an unknown user and a missing CSRF token are refused"

# alice: read and write.
sign_in alice "$TODO_ALICE_PASSWORD"
cookie=$(header login-post set-cookie)
[[ $cookie == todo_session=*"Path=/fn/$tenant/todos"*HttpOnly* ]] || fail "session cookie: $cookie"
expect_body home "alice"
expect_body home 'class="add"'
pass "alice signs in: HttpOnly session cookie for the function's path; the page has the add form"

text="smoke $(date +%s)-$RANDOM"
status=$(request no-token -H 'HX-Request: true' --data-urlencode "text=$text" "$app/todos")
expect_status no-token "$status" 403
status=$(hx add --data-urlencode "text=$text" --data-urlencode "filter=all" "$app/todos")
expect_status add "$status" 200
expect_body add 'id="todos"'
expect_body add "$text"
id=$(grep -B1 -F "<span class=\"text\">$text" "$work/add.body" | grep -o 'todos/[0-9a-f-]\{36\}/toggle' | cut -d/ -f2)
[[ -n $id ]] || fail "no id for the new todo"
pass "alice adds a todo (403 without the CSRF token)"

status=$(hx empty --data-urlencode "text=  " "$app/todos")
expect_status empty "$status" 422
expect_body empty "A todo needs 1-200 characters."
pass "an empty todo re-renders the list with a message (422)"

status=$(hx toggle --data-urlencode "filter=active" "$app/todos/$id/toggle")
expect_status toggle "$status" 200
expect_no_body toggle "$text"
status=$(hx done-list "$app/?filter=done")
expect_status done-list "$status" 200
expect_body done-list "$text"
[[ $(header done-list vary) == *HX-Request* ]] || fail "fragment without Vary: HX-Request"
expect_no_body done-list "<!DOCTYPE"
pass "ticked off, it leaves the active filter and shows under done"

# bob: read only.
jar="$work/bob"
sign_in bob "$TODO_BOB_PASSWORD"
expect_body home "$text"
expect_body home "You can read this list but not change it."
expect_no_body home 'class="add"'
expect_body home "disabled"
pass "bob signs in and reads the list, without the form or buttons"

status=$(hx bob-add --data-urlencode "text=from bob" "$app/todos")
expect_status bob-add "$status" 403
[[ $(header bob-add hx-retarget) == "#errors" ]] || fail "bob's 403 is not retargeted to #errors"
status=$(hx bob-toggle -X POST "$app/todos/$id/toggle")
expect_status bob-toggle "$status" 403
status=$(hx bob-delete -X DELETE "$app/todos/$id")
expect_status bob-delete "$status" 403
pass "bob's add, toggle and delete get 403 in #errors"

session=$(header login-post set-cookie | sed 's/^todo_session=//; s/;.*//')
status=$(curl -sS -o /dev/null -w '%{http_code}' -b "todo_session=${session}x" "$app/")
[[ $status == 302 ]] || fail "tampered cookie: status $status"
status=$(curl -sS -o /dev/null -w '%{http_code}' -b "todo_session=$session" "$app/")
[[ $status == 200 ]] || fail "the untampered cookie: status $status"
pass "a tampered session cookie counts as signed out"

status=$(request logout --data-urlencode "_csrf=$token" "$app/logout")
expect_status logout "$status" 303
status=$(request after-logout "$app/")
expect_status after-logout "$status" 302
pass "bob signs out"

# alice cleans up.
jar="$work/alice"
request home "$app/" >/dev/null
token=$(token_of home)
status=$(hx clear -X POST "$app/todos/clear-done")
expect_status clear "$status" 200
expect_no_body clear "$text"
pass "alice clears the done todos"
echo "all checks passed"
