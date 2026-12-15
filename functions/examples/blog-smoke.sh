#!/usr/bin/env bash
# Checks the references example (blog.js, blog-authors.js; ADR-0014) on a
# running server with curl: a page of posts with authors and tags in one
# call, a reverse lookup by the indexed field, a restricted delete refused,
# and the document trigger updating the copied author names. Deploy it first:
#
#   functions/examples/deploy.sh references
#   functions/examples/blog-smoke.sh [--tenant <t>]
#
# The server is $TAGLINE_URL (default http://127.0.0.1:9080), with the admin
# login $TAGLINE_ADMIN_USER / $TAGLINE_ADMIN_PASS (default admin / admin).
# It reseeds the example data. Prints each check and exits non-zero at the
# first that fails.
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
# blog <event-json>: sets $status and $body.
blog() {
    local out
    out=$(curl -sS -u "$auth" -X POST "$base/fn/$tenant/blog" -d "$1" -w '\n%{http_code}')
    status=${out##*$'\n'}
    body=${out%$'\n'*}
}
# expect <description> <jq expression that must be true of $body>
expect() { jq -e "$2" <<<"$body" >/dev/null || fail "$1: $body"; pass "$1"; }

blog '{"op":"seed"}'
[[ $status == 201 ]] || fail "seed: status $status: $body"
pass "seeded users, tags and posts"

blog '{"op":"feed"}'
expect "feed: newest first, authors and tags resolved in one call" \
    '[.posts[] | [.id, .author.name, (.tags | join(","))]] == [["p3","Ben","zig,js"],["p2","Ann","sqlite"],["p1","Ann","zig,sqlite"]]'

blog '{"op":"post","id":"p1"}'
expect "post: one document with its references" '.author.id == "u1" and .tags == ["zig","sqlite"]'

blog '{"op":"byAuthor","authorId":"u1"}'
expect "byAuthor: the reverse direction by the indexed authorId" '[.[].id] == ["p2","p1"]'

links=$(curl -fsS -u "$auth" "$base/api/links/$tenant/posts")
jq -e '[.links[] | [.field, .target, .onDelete]] == [["authorId","users","restrict"],["tagIds","tags","ignore"]]' <<<"$links" >/dev/null ||
    fail "links: $links"
pass "links declared: authorId -> users (restrict), tagIds -> tags (ignore)"

blog '{"op":"removeUser","id":"u2"}'
[[ $status == 409 ]] || fail "removeUser u2: status $status, expected 409: $body"
expect "removeUser: refused while the user has posts" '.detail | test("onDelete restrict")'

status=$(curl -sS -o /dev/null -w '%{http_code}' -u "$auth" -X DELETE "$base/api/data/$tenant/tags/t3")
[[ $status == 204 ]] || fail "delete tag t3: status $status"
blog '{"op":"post","id":"p3"}'
expect "a deleted tag (ignore link) shows as null" '.tags == ["zig", null]'

blog '{"op":"rename","id":"u1","name":"Annette"}'
[[ $status == 200 ]] || fail "rename: status $status: $body"
# The trigger runs after the commit, so wait for it.
for _ in $(seq 50); do
    blog '{"op":"byAuthor","authorId":"u1"}'
    jq -e 'all(.[]; .authorName == "Annette")' <<<"$body" >/dev/null && break
    sleep 0.1
done
expect "blog-authors: the trigger updated the copied name in every post" 'all(.[]; .authorName == "Annette")'
