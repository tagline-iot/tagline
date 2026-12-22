#!/usr/bin/env bash
# Provision the LNS payload publisher and dashboard for one platform tenant.
# Requires TAGLINE_URL, TAGLINE_ADMIN_USER and TAGLINE_ADMIN_PASS as for deploy.sh,
# and the tenant secret dashboard-password. The dashboard authenticates itself.
set -euo pipefail
if [[ $# != 1 ]]; then echo "usage: $0 <tenant>" >&2; exit 2; fi
tenant=$1
here=$(cd "$(dirname "$0")" && pwd)
fn=${TAGLINE_FN:-$here/../zig-out/bin/tagline-fn}

"$fn" deploy "$tenant" lns-payload-stream "$here/lns-payload-stream.js" \
    --http --kv r --publish stream:lns-payload
"$fn" deploy "$tenant" lns-payload-dashboard "$here/lns-payload-dashboard.js" \
    --request --public --kv rw --secret dashboard-password --publish stream:lns-payload
"$fn" deploy _default lns-admin-api "$here/lns-admin-api.js" --request
printf 'Open /fn/%s/lns-payload-dashboard/ after an LNS event relay is configured.\n' "$tenant"
