# Platform admin HTMX pages

The pages are separate QuickJS HTTP functions in the reserved `_default` tenant:

- `platform-tenants` lists LNS tenants and loads each tenant's gateways, devices,
  and transport from the platform's authenticated LNS APIs.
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
The pages use the normal authenticated HTTP trigger. Their native LNS API calls
remain protected by the platform admin middleware.
