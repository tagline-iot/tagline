#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
fn=${TAGLINE_FN:-$(cd "$here/../../.." && pwd)/functions/zig-out/bin/tagline-fn}
export TAGLINE_URL=${TAGLINE_URL:-http://127.0.0.1:9080}
export TAGLINE_ADMIN_USER=${TAGLINE_ADMIN_USER:-admin}
export TAGLINE_ADMIN_PASS=${TAGLINE_ADMIN_PASS:-admin}

"$fn" deploy _default platform-tenants "$here/tenants.js" --request
"$fn" deploy _default platform-migrations "$here/migrations.js" --request
"$fn" deploy _default platform-station-certificates "$here/station-certificates.js" --request

cat <<'MSG'
Platform admin pages deployed:
  /fn/_default/platform-tenants/
  /fn/_default/platform-migrations/
  /fn/_default/platform-station-certificates/

These pages use the platform's authenticated HTTP trigger. Tenant management
uses the _default-only tagline:lns-admin Lambda adapter. Migration and
certificate actions use their protected native API routes.
MSG
