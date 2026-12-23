#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
fn=${TAGLINE_FN:-$(cd "$here/../../.." && pwd)/functions/zig-out/bin/tagline-fn}
export TAGLINE_URL=${TAGLINE_URL:-http://127.0.0.1:9080}
export TAGLINE_ADMIN_USER=${TAGLINE_ADMIN_USER:-admin}
export TAGLINE_ADMIN_PASS=${TAGLINE_ADMIN_PASS:-admin}

"$fn" deploy _default platform-tenants "$here/tenants.js" --request
"$fn" deploy _default platform-migrations "$here/migrations.js" --request

cat <<'MSG'
Platform admin pages deployed:
  /fn/_default/platform-tenants/
  /fn/_default/platform-migrations/

Both pages use the platform's authenticated HTTP trigger. Tenant inventory and
migration actions call the protected native LNS API routes.
MSG
