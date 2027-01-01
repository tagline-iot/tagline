#!/usr/bin/env bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
fn=${TAGLINE_FN:-$(cd "$here/../../.." && pwd)/functions/zig-out/bin/tagline-fn}
export TAGLINE_URL=${TAGLINE_URL:-http://127.0.0.1:9080}
export TAGLINE_ADMIN_USER=${TAGLINE_ADMIN_USER:-admin}
export TAGLINE_ADMIN_PASS=${TAGLINE_ADMIN_PASS:-admin}

"$fn" deploy _default platform-tenants "$here/tenants.js" --request \
	--description "Platform admin: tenants, gateways and devices"
"$fn" deploy _default platform-payload-schemas "$here/payload-schemas.js" --request \
	--description "Platform admin: payload schemas, bindings and decoded uplinks"
"$fn" deploy _default platform-deployments "$here/deployments.js" --request \
	--description "Platform admin: deployed functions, jobs and workflows"
"$fn" deploy _default platform-cron-jobs "$here/cron-jobs.js" --request \
	--description "Platform admin: jobs that run on a cron schedule"
"$fn" deploy _default platform-migrations "$here/migrations.js" --request \
	--description "Platform admin: LNS migration downloads and imports"
"$fn" deploy _default platform-station-certificates "$here/station-certificates.js" --request \
	--description "Platform admin: Basic Station certificates"

cat <<'MSG'
Platform admin pages deployed:
  /fn/_default/platform-tenants/
  /fn/_default/platform-payload-schemas/
  /fn/_default/platform-deployments/
  /fn/_default/platform-cron-jobs/
  /fn/_default/platform-migrations/
  /fn/_default/platform-station-certificates/

These pages use the platform's authenticated HTTP trigger. Tenant and
payload schema management use the _default-only tagline:lns-admin Lambda adapter. Deployment, migration
and certificate actions use their protected native API routes.
MSG
