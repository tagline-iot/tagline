# Platform admin HTMX pages

The pages are separate QuickJS HTTP functions in the reserved `_default` tenant:

- `platform-tenants` renders tenant, gateway, and device management in the
  Lambda and uses HTMX forms for mutations. Its server handlers call the
  `_default`-only `tagline:lns-admin` SDK; the browser asset does not call LNS
  management APIs. New tenants get the default EU868 Class A OTAA profile,
  and gateway forms accept latitude, longitude, and altitude.
- `platform-payload-schemas` registers and deletes the payload schemas of a
  tenant, binds them to the ports of its device profiles, and shows the last
  uplinks with their decoded values. It uses the same SDK. A schema that a
  binding, uplink or downlink uses cannot be deleted.
- `platform-deployments` lists every tenant's functions, jobs (workers) and
  workflows with their description and version, and rolls them back or removes
  them. The browser calls the native `/api/deployments` route and the rollback
  and delete routes of `/api/functions`, `/api/workers` and `/api/workflows`.
  A function that a job or workflow runs cannot be removed first.
- `platform-cron-jobs` adds, edits, pauses, rolls back and removes the jobs
  with a cron schedule, and shows when each runs next. It uses the same
  routes as `platform-deployments`, and shares its browser script.
- `platform-migrations` presents the LNS / Join / AppKey upload flow. Upload and
  migration actions still go to the native `/api/lns/migrations` routes, where
  platform authentication and secure staging are enforced.
- `platform-station-certificates` manages Basic Station mTLS certificates and
  downloads the gateway trust CA, client certificate, and client key.

Deploy the pages from the repository root:

```sh
make tagline-platform-admin-deploy
```

Open `/fn/_default/platform-tenants/` or
`/fn/_default/platform-station-certificates/`. Page navigation uses HTMX fragments with
out-of-band updates for the browser title, page heading, and active sidebar.
The pages use the normal authenticated HTTP trigger. Cross-tenant LNS calls
from `tagline:lns-admin` are backed by the host's configured operator API key
and are only available to functions running in `_default`.
