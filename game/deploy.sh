#!/usr/bin/env bash
# Deploys Star Settlers to a tenant of a running tagline server.
#
#   export TAGLINE_URL=http://127.0.0.1:9080 TAGLINE_ADMIN_USER=admin TAGLINE_ADMIN_PASS=admin
#   game/deploy.sh [--tenant <t>] [--speed <n>] [--pirates <systems>] [--bots <n>] [--round-ms <n>]
#                  [--opens <time>] [--new-round [--abandon]]
#
# --speed (default 100) is how much faster than real time the universe runs:
# buildings, research, production and flights. It is kept in the document
# game_settings/universe, so running this again with another speed changes a
# running universe; without --speed an existing universe keeps its settings. The
# settings page (game-admin) does the same without changing what was produced
# at the old speed, and has every other setting.
#
# --pirates (0 to 100) is how many planets of pirates there are at least: 20 in a
# new universe, and as many as before in an existing one.
#
# --bots (0 to 12) is how many computer players take part: 6 in a new universe,
# and as many as before in an existing one.
#
# --opens is when a new universe, or the round of --new-round, opens, as `date
# -d` reads it: "2027-01-15 18:00", "+2 days". Until then commanders can sign up,
# but give no orders. Without it, it opens at once.
#
# --new-round begins the next round after somebody has won: it DELETES the world
# (planets, fleets, alliances, messages). Accounts, settings and the hall of fame
# stay. With --abandon it does so although nobody has won.
#
# Running it again deploys new versions of what changed and keeps the world.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
fn=${TAGLINE_FN:-$here/../functions/zig-out/bin/tagline-fn}
export TAGLINE_URL=${TAGLINE_URL:-http://127.0.0.1:9080}
export TAGLINE_ADMIN_USER=${TAGLINE_ADMIN_USER:-admin}
export TAGLINE_ADMIN_PASS=${TAGLINE_ADMIN_PASS:-admin}
tenant=game speed='' pirates=null round_ms=2000 bots=null opens=null begin=false abandon=false

while (($#)); do
    case "$1" in
    -h | --help) sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --tenant) tenant=${2:?--tenant needs a value}; shift 2 ;;
    --speed) speed=${2:?--speed needs a value}; shift 2 ;;
    --pirates) pirates=${2:?--pirates needs a value}; shift 2 ;;
    --bots) bots=${2:?--bots needs a value}; shift 2 ;;
    --round-ms) round_ms=${2:?--round-ms needs a value}; shift 2 ;;
    --opens)
        opens=$(date -d "${2:?--opens needs a time}" +%s)000 || exit 2
        shift 2
        ;;
    --new-round) begin=true; shift ;;
    --abandon) abandon=true; shift ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[[ -x $fn ]] || { echo "error: $fn not found; build it with: (cd functions && zig build)" >&2; exit 1; }

api() { curl -fsS -u "$TAGLINE_ADMIN_USER:$TAGLINE_ADMIN_PASS" "$@"; }
step() { printf '==> %s\n' "$*"; }
# Runs a command without its output, unless it fails.
quiet() {
    local out
    out=$("$@" 2>&1) || { printf '%s\n' "$out" >&2; return 1; }
}

step "Secrets"
# Made once; running this again keeps them, and with them every session.
for name in game-session-key game-csrf; do
    "$fn" secret list "$tenant" 2>/dev/null | grep -q "\"$name\"" ||
        openssl rand -base64 32 | "$fn" secret set "$tenant" "$name" - >/dev/null
done

step "Settings and indexes"
settings=$TAGLINE_URL/api/data/$tenant/game_settings/universe
if ! known=$(api "$settings" 2>/dev/null); then
    api -X PUT "$settings" -o /dev/null -d '{}'
    known=
fi
if [[ -n $speed || $known != *economySpeed* ]]; then
    speed=${speed:-100}
    # Everything else that is set stays.
    api -X PATCH "$settings" -o /dev/null -d "{\"economySpeed\": $speed, \"fleetSpeed\": $speed, \"roundMs\": $round_ms}"
fi
# Every field a query filters or sorts by.
for index in game_planets/ownerId game_planets/dueAt game_players/dueAt \
    game_missions/ownerId game_missions/targetOwnerId game_missions/to game_missions/dueAt \
    game_reports/playerId game_reports/at game_debris/updatedAt game_battles/endedAt \
    game_messages/room game_messages/at game_presence/seenAt \
    game_offers/sellerId game_offers/at game_orders/ownerId game_orders/nextAt; do
    api -X PUT "$TAGLINE_URL/api/indexes/$tenant/$index" -o /dev/null
done

step "Assets"
"$fn" asset put "$tenant" "$here/assets" --prefix game | tail -1
# The map calculates with the same rules in the browser.
"$fn" asset put "$tenant" "$here/src/rules/chart.js" --prefix game/rules | tail -1
# Goes into the address of every file, so that browsers load what changed.
version=$(cd "$here" && find assets src/rules/chart.js -type f -print0 | LC_ALL=C sort -z |
    xargs -0 sha256sum | sha256sum | cut -c1-12)
api -X PUT "$TAGLINE_URL/api/data/$tenant/game_settings/assets" -o /dev/null -d "{\"version\": \"$version\"}"

world=(--documents game_players=rw --documents game_planets=rw
    --documents game_missions=rw --documents game_battles=rw --documents game_debris=rw
    --documents game_reports=rw --documents game_inbox=rw --documents game_map=rw --documents game_rounds=rw
    --publish 'stream:player-*')

# task <name> <file> [options]: a function only the workflows run.
task() {
    local name=$1 file=$2
    shift 2
    quiet "$fn" deploy "$tenant" "$name" "$here/src/tasks/$file.js" --no-trigger \
        --documents game_settings=r "${world[@]}" "$@"
    echo "    $name"
}

here_now=(--documents game_players=r --documents game_presence=rw
    --publish 'stream:player-*' --publish stream:world)

step "Workflow tasks"
task game-queue-advance queue-advance --description "Finishes buildings, units and research"
task game-mission-arrive mission-arrive --publish stream:world --description "A fleet reaches its target"
task game-battle-round battle-round --cpu-ms 5000 --timeout-ms 10000 --memory-mb 64 \
    --description "Fights one round of a battle"
task game-battle-settle battle-settle --publish stream:world --workflow game-return --cpu-ms 1000 --memory-mb 64 \
    --description "Loot, debris, repairs and the way home"
task game-battle-report battle-report --memory-mb 32 --description "Reports a battle to one side"
task game-mission-land mission-land --description "A fleet is home again"
quiet "$fn" deploy "$tenant" game-presence-leave "$here/src/tasks/presence-leave.js" --no-trigger \
    "${here_now[@]}" --description "A commander closed the last page"

step "Workflows"
for name in queue return mission absence; do
    quiet "$fn" workflow deploy "$tenant" "game-$name" "$here/workflows/$name.json"
    echo "    game-$name"
done
starts=(--workflow game-queue --workflow game-return --workflow game-mission)

step "Web app, trigger and jobs"
quiet "$fn" deploy "$tenant" game "$here/src/app.js" --request --public "${world[@]}" "${starts[@]}" \
    --documents game_accounts=rw --documents game_settings=rw --documents game_rankings=r \
    --documents game_messages=rw --documents game_chats=rw --documents game_presence=r --documents game_bots=rw \
    --documents game_alliances=rw --documents game_offers=rw --documents game_orders=rw \
    --publish stream:world --secret game-session-key --secret game-csrf \
    --cpu-ms 300 --memory-mb 32 --concurrency 16 --description "Star Settlers: the web app"
quiet "$fn" deploy "$tenant" game-orders "$here/src/tasks/orders.js" --every 5 --documents game_settings=r \
    "${world[@]}" "${starts[@]}" --documents game_orders=rw --documents game_bots=rw --documents game_alliances=r \
    --cpu-ms 2000 --timeout-ms 20000 --memory-mb 64 --concurrency 1 --description "Sends the fleets of standing orders"
quiet "$fn" deploy "$tenant" game-notify "$here/src/tasks/notify.js" --on game_reports:create \
    --publish 'stream:player-*' --description "Tells players about new reports"
quiet "$fn" deploy "$tenant" game-presence "$here/src/tasks/presence.js" \
    --on-stream 'player-*:connect,disconnect' --workflow game-absence "${here_now[@]}" \
    --description "Shows who is online"
quiet "$fn" deploy "$tenant" game-world-tick "$here/src/tasks/world-tick.js" --every 30 --documents game_settings=r \
    "${world[@]}" "${starts[@]}" --documents game_messages=rw --documents game_offers=rw --publish stream:world \
    --cpu-ms 2000 --timeout-ms 20000 --memory-mb 64 --concurrency 1 \
    --description "Repairs, pirates and cleaning up"
quiet "$fn" worker deploy "$tenant" game-leaderboard "$here/src/tasks/leaderboard.js" --cron '* * * * *' \
    --documents game_planets=r --documents game_missions=r --documents game_players=r \
    --documents game_rankings=rw --documents game_rounds=rw --documents game_reports=rw --documents game_inbox=rw \
    --documents game_alliances=r --publish stream:world --publish 'stream:player-*' --cpu-ms 5000 --timeout-ms 20000 \
    --memory-mb 128 --description "Counts points and writes the ranking"
quiet "$fn" deploy "$tenant" game-seed "$here/src/tasks/seed.js" --http --cpu-ms 2000 \
    --documents game_players=rw --documents game_planets=rw --documents game_settings=rw \
    --documents game_map=rw --documents game_bots=rw --documents game_presence=rw --documents game_rounds=r --memory-mb 64 \
    --publish stream:world --description "Founds pirates and computer players"
quiet "$fn" deploy "$tenant" game-bots "$here/src/tasks/bots.js" --every 5 --documents game_settings=r \
    "${world[@]}" "${starts[@]}" --documents game_messages=rw --documents game_chats=rw \
    --documents game_presence=rw --documents game_rankings=r --documents game_bots=rw \
    --documents game_alliances=rw --documents game_offers=rw \
    --publish stream:world --cpu-ms 3000 --timeout-ms 20000 --memory-mb 64 --concurrency 1 \
    --description "Computer players take their turns"

quiet "$fn" deploy "$tenant" game-round "$here/src/tasks/round.js" --http --cpu-ms 5000 --timeout-ms 20000 \
    "${world[@]}" --documents game_settings=rw --documents game_accounts=rw --documents game_offers=rw \
    --documents game_orders=rw --documents game_alliances=rw --documents game_bots=rw --documents game_presence=rw \
    --documents game_messages=rw --documents game_chats=rw --documents game_rankings=rw --memory-mb 64 \
    --description "Opens a round, and clears the world of the one before"

# Without --public: only the admin login of the server opens it.
quiet "$fn" deploy "$tenant" game-admin "$here/src/admin.js" --request "${world[@]}" \
    --documents game_settings=rw --documents game_bots=rw --documents game_presence=rw \
    --publish stream:world --secret game-csrf --cpu-ms 5000 --timeout-ms 20000 --memory-mb 64 \
    --concurrency 1 --description "Star Settlers: the settings, for the administrator"

step "Round"
# A large world takes several calls to clear. The administrator can stop in
# between: the next deployment goes on.
for ((call = 0; ; call++)); do
    answer=$("$fn" invoke "$tenant" game-round "{\"opensAt\": $opens, \"begin\": $begin, \"abandon\": $abandon}") ||
        { printf '%s\n' "$answer" >&2; exit 1; }
    grep -Eq '"done": *true' <<<"$answer" && break
    grep -Eq '"done": *false' <<<"$answer" && ((call < 1000)) || { printf '%s\n' "$answer" >&2; exit 1; }
    # What is left of it is cleared; do not begin yet another.
    begin=false opens=null
done

step "Pirates and computer players"
"$fn" invoke "$tenant" game-seed "{\"systems\": $pirates, \"bots\": $bots}"

printf '\nOpen %s/fn/%s/game/\nSettings, with the admin login: %s/fn/%s/game-admin/\n' \
    "$TAGLINE_URL" "$tenant" "$TAGLINE_URL" "$tenant"
