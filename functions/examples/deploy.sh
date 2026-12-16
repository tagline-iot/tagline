#!/usr/bin/env bash
# Deploys the examples to one tenant: all of them, or only the cases named.
# See docs/guides/test-functions-workers-and-streams.md.
#
#   export TAGLINE_URL=http://127.0.0.1:9080 TAGLINE_ADMIN_USER=admin TAGLINE_ADMIN_PASS=admin
#   functions/examples/deploy.sh [--tenant <t>] [--mqtt <url>] [case...]
#
#   functions/examples/deploy.sh                    # everything, tenant acme
#   functions/examples/deploy.sh websocket          # only the chat function
#   functions/examples/deploy.sh http documents     # several cases
#   functions/examples/deploy.sh --tenant demo cron
#   functions/examples/deploy.sh --list             # the cases
#
# --mqtt defaults to mqtt://127.0.0.1:1884 (the server itself listens on 1883).
# --idp is the token issuer for the auth case (default http://127.0.0.1:8000/,
# where functions/examples/fake-idp.py serve listens).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
fn=${TAGLINE_FN:-$here/../zig-out/bin/tagline-fn}
# The same defaults as `make tagline-host-run`; export these to override.
export TAGLINE_URL=${TAGLINE_URL:-http://127.0.0.1:9080}
export TAGLINE_ADMIN_USER=${TAGLINE_ADMIN_USER:-admin}
export TAGLINE_ADMIN_PASS=${TAGLINE_ADMIN_PASS:-admin}
tenant=acme
mqtt=mqtt://127.0.0.1:1884
idp=http://127.0.0.1:8000/

# case: the functions or workers it deploys, and what it shows.
cases=(
    "http|hello orders|HTTP lambdas"
    "api|api|Public HTTP lambda that receives the whole request (headers, cookies, query)"
    "redux|workflow|Order workflow on tagline:redux: a state machine kept per order"
    "htmx|board|htmx page: live board with forms, CSRF and SSE; open /fn/<tenant>/board/"
    "todo|todos|htmx todo list on redux and underscore, sign-in, read/write roles; open /fn/<tenant>/todos/"
    "auth|notes|JWT (RS256 via JWKS) auth, scopes, roles, API key; run fake-idp.py serve"
    "documents|order-audit settings-watch|Document triggers (all changes; one document)"
    "pipeline|pipeline-start pipeline-price pipeline-finish|Linear pipeline: each function hands its output to the next through the outbox"
    "order-flow|order-flow-validate order-flow-price order-flow-reserve order-flow-store order-flow order-flow-start|The pipeline as a workflow: choice, retry and catch declared in order-flow.json"
    "references|blog blog-authors|Posts, users, tags and comments: includes, links (restrict, nullify, cascade), a copied name kept current"
    "schedule|heartbeat|Schedule trigger every 5 s"
    "mqtt|ingest|MQTT worker on sensors/+/telemetry"
    "cron|report|Cron worker every minute"
    "websocket|chat|Stream trigger for WebSocket messages"
)

usage() {
    sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
    echo
    list
}

list() {
    echo "cases (a function name works too):"
    for entry in "${cases[@]}"; do
        IFS='|' read -r name members description <<<"$entry"
        printf '  %-10s %-28s %s\n' "$name" "$members" "$description"
    done
}

step() { printf '\n==> %s\n' "$*"; }

# link <collection> <field> <target> <onDelete>: declare a link (and the
# field's index) through the admin API.
link() {
    curl -fsS -u "$TAGLINE_ADMIN_USER:$TAGLINE_ADMIN_PASS" -X PUT \
        "$TAGLINE_URL/api/links/$tenant/$1/$2" -d "{\"target\":\"$3\",\"onDelete\":\"$4\"}"
    echo
}

deploy_one() {
    case "$1" in
    hello)
        step "HTTP lambda: hello"
        "$fn" deploy "$tenant" hello "$here/hello.js" --http --kv rw ;;
    orders)
        step "HTTP lambda that writes documents: orders"
        "$fn" deploy "$tenant" orders "$here/orders.js" --http --documents orders=rw ;;
    api)
        step "Public HTTP lambda with the whole request as its event: api"
        "$fn" deploy "$tenant" api "$here/api.js" --request --public --kv rw ;;
    notes)
        step "HTTP lambda with token auth: notes (issuer $idp)"
        local jwks="${idp%/}/.well-known/jwks.json"
        "$fn" secret set "$tenant" jwks-url "$jwks"
        "$fn" secret set "$tenant" jwt-issuer "$idp"
        "$fn" secret set "$tenant" jwt-audience notes-api
        # Generated once; re-running the case keeps them.
        if ! "$fn" secret list "$tenant" | grep -q '"service-key"'; then
            openssl rand -hex 32 | "$fn" secret set "$tenant" service-key -
        fi
        if ! "$fn" secret list "$tenant" | grep -q '"ops-api-key"'; then
            local key
            key=$(openssl rand -hex 16)
            printf '%s' "$key" | "$fn" secret set "$tenant" ops-api-key -
            echo "ops API key (x-api-key for POST /service/token): $key"
        fi
        "$fn" deploy "$tenant" notes "$here/auth.js" --request --public --documents notes=rw \
            --jwks "$jwks" --secret jwks-url --secret jwt-issuer --secret jwt-audience \
            --secret service-key --secret ops-api-key ;;
    workflow)
        step "Redux state machine per order: workflow"
        "$fn" deploy "$tenant" workflow "$here/workflow.js" --request --public \
            --documents workflow_orders=rw --publish stream:orders ;;
    board)
        step "htmx page with live updates: board"
        # Generated once; re-running the case keeps it (and open pages' tokens).
        if ! "$fn" secret list "$tenant" | grep -q '"board-csrf"'; then
            openssl rand -base64 32 | "$fn" secret set "$tenant" board-csrf -
        fi
        "$fn" deploy "$tenant" board "$here/board.js" --request --public \
            --documents cards=rw --publish stream:board --secret board-csrf ;;
    todos)
        step "htmx todo list with sign-in and roles: todos"
        # Generated once; re-running the case keeps them.
        local key
        for key in todo-csrf todo-session-key; do
            if ! "$fn" secret list "$tenant" | grep -q "\"$key\""; then
                openssl rand -base64 32 | "$fn" secret set "$tenant" "$key" -
            fi
        done
        # The users, with Argon2id hashes made here by `tagline-fn run`. Set
        # TODO_ALICE_PASSWORD and TODO_BOB_PASSWORD to choose the passwords
        # (and to replace the users); otherwise they are generated once.
        if [[ -n ${TODO_ALICE_PASSWORD:-} || -n ${TODO_BOB_PASSWORD:-} ]] ||
            ! "$fn" secret list "$tenant" | grep -q '"todo-users"'; then
            local alice=${TODO_ALICE_PASSWORD:-$(openssl rand -hex 8)}
            local bob=${TODO_BOB_PASSWORD:-$(openssl rand -hex 8)}
            local work hasher
            work=$(mktemp -d)
            hasher="$work/hash.js"
            printf '%s\n' 'import { hashPassword } from "tagline:crypto";' \
                'export const handler = (event) => hashPassword(event.password);' >"$hasher"
            hash() { "$fn" run "$hasher" "$(python3 -c 'import json, sys; print(json.dumps({"password": sys.argv[1]}))' "$1")"; }
            printf '{"alice": {"hash": %s, "roles": ["read", "write"]}, "bob": {"hash": %s, "roles": ["read"]}}' \
                "$(hash "$alice")" "$(hash "$bob")" | "$fn" secret set "$tenant" todo-users -
            rm -rf "$work"
            echo "todo users: alice / $alice (read, write), bob / $bob (read)"
        fi
        "$fn" asset put "$tenant" "$here/todo-assets" --prefix todo
        "$fn" deploy "$tenant" todos "$here/todo.js" --request --public \
            --documents todo_lists=rw --secret todo-users --secret todo-session-key --secret todo-csrf \
            --capture-events ;;
    order-audit)
        step "Document trigger on every orders change: order-audit"
        "$fn" deploy "$tenant" order-audit "$here/order-audit.js" \
            --on orders:create,update,delete --documents audit=w --publish stream:orders ;;
    pipeline-start)
        step "Pipeline entry, HTTP: pipeline-start -> pipeline-price"
        "$fn" deploy "$tenant" pipeline-start "$here/pipeline/start.js" --http \
            --documents pipeline_runs=rw --publish function:pipeline-price ;;
    pipeline-price)
        step "Pipeline step 2: pipeline-price -> pipeline-finish"
        "$fn" deploy "$tenant" pipeline-price "$here/pipeline/price.js" \
            --documents pipeline_runs=rw --publish function:pipeline-finish ;;
    pipeline-finish)
        step "Pipeline step 3: pipeline-finish stores the order"
        "$fn" deploy "$tenant" pipeline-finish "$here/pipeline/finish.js" \
            --documents pipeline_runs=rw --documents orders=rw ;;
    order-flow-validate | order-flow-price | order-flow-reserve | order-flow-store)
        local state=${1#order-flow-} documents='{}'
        case "$state" in
        reserve) documents='{"order_flow_reservations":["read","write"]}' ;;
        store) documents='{"order_flow_orders":["read","write"]}' ;;
        esac
        step "Workflow task $state, with no trigger: only the workflow runs it: $1"
        "$fn" deploy "$tenant" "$1" "$here/order-flow/$state.js" \
            --manifest <(printf '{"triggers":[],"grants":{"documents":%s}}' "$documents") ;;
    order-flow)
        step "Workflow order-flow (ADR-0016): validate, price, choice, reserve with retry and catch, store"
        "$fn" workflow deploy "$tenant" order-flow "$here/order-flow/order-flow.json" ;;
    order-flow-start)
        step "Workflow entry, HTTP: order-flow-start starts a run of order-flow"
        "$fn" deploy "$tenant" order-flow-start "$here/order-flow/start.js" --http --workflow order-flow ;;
    blog)
        step "Related collections (ADR-0014, ADR-0015): links posts.authorId -> users (restrict), posts.tagIds -> tags (nullify), comments.postId -> posts (cascade)"
        link posts authorId users restrict
        link posts tagIds tags nullify
        link comments postId posts cascade
        "$fn" deploy "$tenant" blog "$here/blog.js" --http \
            --documents posts=rw --documents users=rw --documents tags=rw --documents comments=rw ;;
    blog-authors)
        step "Document trigger on users updates, copies the name into posts: blog-authors"
        "$fn" deploy "$tenant" blog-authors "$here/blog-authors.js" \
            --on users:update --documents users=r --documents posts=rw ;;
    settings-watch)
        step "Document trigger on one document (settings/global, updates only): settings-watch"
        "$fn" deploy "$tenant" settings-watch "$here/settings-watch.js" --on settings/global:update --kv rw ;;
    heartbeat)
        step "Schedule trigger every 5 s: heartbeat"
        "$fn" deploy "$tenant" heartbeat "$here/heartbeat.js" --every 5 --kv rw --publish stream:metrics ;;
    ingest)
        step "MQTT worker on sensors/+/telemetry from $mqtt: ingest"
        "$fn" worker deploy "$tenant" ingest "$here/ingest.js" \
            --source "$mqtt" --topic 'sensors/+/telemetry' --batch 10 --max-wait-ms 200 \
            --documents readings=w --publish stream:metrics ;;
    report)
        step "Cron worker every minute: report"
        "$fn" worker deploy "$tenant" report "$here/report.js" --cron '* * * * *' \
            --documents readings=r --documents reports=w ;;
    chat)
        step "Stream trigger for WebSocket messages on chat: chat"
        "$fn" deploy "$tenant" chat "$here/chat.js" \
            --on-stream chat:message,connect,disconnect --publish stream:chat ;;
    *)
        return 1 ;;
    esac
}

selected=()
while (($#)); do
    case "$1" in
    -h | --help) usage; exit 0 ;;
    --list) list; exit 0 ;;
    --tenant) tenant=${2:?--tenant needs a value}; shift 2 ;;
    --mqtt) mqtt=${2:?--mqtt needs a value}; shift 2 ;;
    --idp) idp=${2:?--idp needs a value}; shift 2 ;;
    -*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) selected+=("$1"); shift ;;
    esac
done
((${#selected[@]})) || selected=(all)

# Expand case names to function names, keeping order and dropping repeats.
names=()
add() { [[ " ${names[*]-} " == *" $1 "* ]] || names+=("$1"); }
for want in "${selected[@]}"; do
    found=false
    for entry in "${cases[@]}"; do
        IFS='|' read -r name list_ description <<<"$entry"
        read -ra members <<<"$list_"
        if [[ $want == all || $want == "$name" ]]; then
            for m in "${members[@]}"; do add "$m"; done
            found=true
        elif [[ " ${members[*]} " == *" $want "* ]]; then
            add "$want"
            found=true
        fi
    done
    $found || { echo "unknown case: $want" >&2; list >&2; exit 2; }
done

if [[ ! -x $fn ]]; then
    echo "error: $fn not found; build it with: (cd functions && zig build)" >&2
    exit 1
fi
status=$(curl -s -o /dev/null -w '%{http_code}' -u "$TAGLINE_ADMIN_USER:$TAGLINE_ADMIN_PASS" "$TAGLINE_URL/api/functions/$tenant" || true)
case "$status" in
200) ;;
000) echo "error: no server at $TAGLINE_URL; start it with: make tagline-host-run (or set TAGLINE_URL)" >&2; exit 1 ;;
404) echo "error: $TAGLINE_URL has no functions API; it is probably a server built before functions existed. Restart it: make tagline-host-run" >&2; exit 1 ;;
401 | 403) echo "error: $TAGLINE_URL rejected user '$TAGLINE_ADMIN_USER'; set TAGLINE_ADMIN_USER and TAGLINE_ADMIN_PASS to the server's admin login" >&2; exit 1 ;;
*) echo "warning: $TAGLINE_URL/api/functions/$tenant answered $status; trying anyway" >&2 ;;
esac

for name in "${names[@]}"; do deploy_one "$name"; done

step "Deployed to $tenant: ${names[*]}"
"$fn" list "$tenant" | jq -c '.functions[] | {name, version, triggers: .manifest.triggers}' 2>/dev/null || "$fn" list "$tenant"
"$fn" worker list "$tenant" | jq -c '.workers[] | {name, state: .status.state, nextRunAtMs: .status.nextRunAtMs}' 2>/dev/null || "$fn" worker list "$tenant"
