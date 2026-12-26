# Deploy Tagline to Google Cloud

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Initial topology](#initial-topology)
- [Cloud resources](#cloud-resources)
- [Files and permissions on the VM](#files-and-permissions-on-the-vm)
- [Build and install releases](#build-and-install-releases)
- [systemd services](#systemd-services)
- [Basic Station certificates](#basic-station-certificates)
- [Backups and restore](#backups-and-restore)
- [First deployment and upgrade checklist](#first-deployment-and-upgrade-checklist)
- [Current gaps before this is an executable deployment](#current-gaps-before-this-is-an-executable-deployment)
- [References](#references)

</details>
<!-- docs-nav:end -->

This guide describes the first production deployment target: one Google Compute
Engine VM running the Tagline platform host and the integrated LoRaWAN network
server. Terraform owns cloud resources; systemd owns long-running processes.
This is a deployment design and runbook. Terraform configuration, production
unit files, artifact publishing, and automated backups still need to be added.

## Initial topology

Use the Warsaw region, **europe-central2**, as the first region to try from
Lithuania. Google also offers the Finland region, **europe-north1**. Confirm
latency from the actual gateways before committing; the region picker can
compare location, latency, and price:
[Google Cloud locations](https://cloud.google.com/about/locations).

Use one VM and one persistent data disk initially. **e2-small** has 2 GB of RAM
and a half-vCPU share. **e2-medium** has 4 GB and a full vCPU share, so it is
the safer initial size for the LNS, platform host, QuickJS workers, and reverse
proxy together. Both are shared-core machine types; Google documents their
memory and CPU allocations in the [E2 machine type reference](https://docs.cloud.google.com/compute/docs/general-purpose-machines).
The machine type should remain a Terraform variable so it can be increased
without changing the deployment design.

    Gateways
      ├─ Semtech UDP :1700 ───── systemd socket ─────┐
      └─ Basic Station WSS :8443 ────────────────────┤
                                                      v
                                         tagline lns serve
                                          ├─ LNS SQLite
                                          ├─ Join SQLite
                                          └─ private Unix RPC socket
                                                      |
    Browser ─ HTTPS :443 ─ Caddy ── loopback HTTP ───┤
                                         tagline host
                                          ├─ platform SQLite
                                          └─ QuickJS functions

The platform host listens on port **9080**. Keep that port out of the GCP
ingress rules. Caddy terminates HTTPS on port **443** and proxies to the
platform host. Basic Station connects directly to the LNS on port **8443**; do
not terminate its TLS at Caddy unless the proxy is deliberately configured to
preserve and authenticate the gateway client certificate.

## Cloud resources

Terraform should create:

- A VPC network and firewall rules.
- A static external IPv4 address.
- One Compute Engine instance and a persistent data disk.
- A narrowly scoped VM service account for reading release artifacts and
  writing backups.
- Optionally, a Cloud DNS A record if the DNS zone is managed in this project.

Use variables for the project ID, zone, VM size, disk size, SSH source CIDRs,
admin hostname, Station hostname, artifact location, and backup bucket. The
project ID and public hostnames are needed before creating a real plan.

Allow inbound traffic only for:

| Port | Protocol | Purpose |
| --- | --- | --- |
| 22 | TCP | SSH, restricted to operator CIDRs |
| 80 | TCP | HTTP redirect and ACME validation for Caddy |
| 443 | TCP | HTTPS platform and tenant function pages |
| 1700 | UDP | Semtech UDP gateways |
| 8443 | TCP | Basic Station WSS |

Do not open **9080** (platform HTTP), **1680** (application UDP), **1883**
(MQTT), the LNS RPC socket, or any LNS metrics listener to the internet. The
VM's service account should not have project-wide editor permissions.

Store Terraform state in a separate, versioned Cloud Storage bucket. Create
that bucket as a one-time bootstrap step before the main Terraform workspace.
Keep application passwords and private keys out of Terraform variables,
metadata, and state. Terraform's sensitive marking hides output; it does not
keep a value out of state.

## Files and permissions on the VM

Run both Tagline processes as a dedicated **tagline** system user. Keep
application state on the attached persistent disk, not in a release directory:

    /opt/tagline/releases/<version>/       immutable application release
    /opt/tagline/current                   symlink to the active release
    /var/lib/tagline/lns/lns.sqlite3       LNS database
    /var/lib/tagline/lns/join.sqlite3      Join database
    /var/lib/tagline/lns/operator.key      local LNS RPC key
    /var/lib/tagline/host/tagline.db       platform host database
    /var/lib/tagline/station/              Basic Station TLS and client map files
    /var/log/tagline/                      service logs
    /etc/tagline/                          root-owned environment and unit config

The directory holding **operator.key** must be owned by **tagline** and mode
0700; the LNS init command rejects a less restrictive key directory. Keep the
operator key and private certificate keys readable only by the service account
and root. Store the platform admin password in a root-owned environment file
with mode 0600.

The LNS RPC key is generated by **tagline lns init**. The host must receive
that same key as **TAGLINE_LNS_RPC_API_KEY**. A root-owned launcher can read
the key file, export the variable, and exec the Tagline binary; this avoids
copying the key into Terraform state or a unit file.

## Build and install releases

Do not compile the Zig application on the production VM. Build a versioned
Linux release in CI or on a build machine and publish it to a private artifact
bucket. The release must contain:

- The optimized **tagline** binary.
- The **web/** static assets used by the login page, TailAdmin layout, and
  platform functions.
- The Station certificate generation script and any required runtime files.
- The systemd units and service launcher.

Keep releases immutable under **/opt/tagline/releases/<version>** and
atomically switch **/opt/tagline/current** to activate a release. Do not put
SQLite databases, generated keys, certificates, or uploaded tenant assets
inside the release directory.

Deploy platform admin QuickJS functions after the host is running, using the
existing **make tagline-platform-admin-deploy** workflow with the VM URL and
admin credentials supplied by the deployment environment. This is a separate
application deployment step from Terraform resource creation.

## systemd services

Install three units:

1. **tagline-lns.socket** owns UDP port 1700, with
   **FileDescriptorName=gwmp** and **Service=tagline-lns.service**.
2. **tagline-lns.service** runs the full LNS with **--udp-listen-fd gwmp**,
   Basic Station WSS, in-process Join, and a private Unix RPC socket. Use
   **Type=notify**, **Restart=on-failure**, and a stop timeout longer than the
   LNS drain timeout.
3. **tagline-host.service** runs the platform host with **Type=simple**,
   **Restart=on-failure**, and an ordering dependency on the LNS service.

The Zig **lns serve** implementation supports UDP socket activation and
systemd readiness notification. The OCaml blue/green template is for the
standalone UDP-only **lorawan serve**; its shared-lock handover is not the
deployment model for the integrated LNS. Borrow the socket and readiness
patterns from the OCaml files, not the two-color service arrangement.

Initialize the LNS once before starting the services:

    install -d -o tagline -g tagline -m 0700 /var/lib/tagline/lns
    sudo -u tagline /opt/tagline/current/tagline lns init \
      --db /var/lib/tagline/lns/lns.sqlite3 \
      --operator-key-file /var/lib/tagline/lns/operator.key

The LNS service should use arguments equivalent to:

    /opt/tagline/current/tagline lns serve \
      --db /var/lib/tagline/lns/lns.sqlite3 \
      --join=in-process \
      --join-db /var/lib/tagline/lns/join.sqlite3 \
      --rpc-unix /run/tagline/lns-rpc.sock \
      --udp-listen-fd gwmp \
      --station-listen 0.0.0.0:8443 \
      --station-public-uri wss://station.example.com:8443 \
      --station-tls-cert /var/lib/tagline/station/station-cert.pem \
      --station-tls-key /var/lib/tagline/station/station-key.pem \
      --station-mux 0000000000000001 \
      --station-client-ca /var/lib/tagline/station/station-dev-ca.pem \
      --station-client-map /var/lib/tagline/station/station-client-map

Replace the example hostname and mux EUI with the deployment's values. The
host service uses **TAGLINE_DB_PATH** for its own database,
**TAGLINE_FRONTEND_PATH=/opt/tagline/current/web**,
**TAGLINE_LNS_RPC_UNIX=/run/tagline/lns-rpc.sock**, and the matching operator
key. Set **TAGLINE_LNS_DB_PATH** and **TAGLINE_LNS_JOIN_DB_PATH** to the
matching files passed to **lns serve** so the platform migration page can
create online backups for download. It also needs **TAGLINE_ADMIN_USER**,
**TAGLINE_ADMIN_PASS**, and a persistent log directory.

When Caddy is the trusted TLS-terminating reverse proxy, set
**TAGLINE_TRUSTED_REVERSE_PROXY=true** so the host can use the forwarded client
scheme and address. The current host binding may listen on all VM interfaces
in this mode, so the GCP firewall must continue to block port **9080**; Caddy
should be the only public path to the host.

## Basic Station certificates

The platform admin page can generate or regenerate the Station certificate
set for a public host and gateway EUI. The generated private development CA
signs the Station server certificate and the gateway client certificate. The
gateway must be configured with the downloaded trust CA, client certificate,
and private key. The server certificate hostname must match the host in
**--station-public-uri**.

The certificate page writes into the configured Station state directory; the
production host unit must set **TAGLINE_LNS_STATION_CERT_DIR** to that
directory and the certificate script path to the copy in the active release.
After generation, restart **tagline-lns.service** so it loads the new server
certificate. Rotating the CA invalidates every gateway certificate issued by
the old CA; distribute the new gateway bundle to each gateway being rotated.

## Backups and restore

The platform admin migration page downloads online snapshots of **lns.sqlite3**
and **join.sqlite3**, plus the Basic Station server and gateway certificate
files. Store those downloads securely; the databases contain AppKeys and the
certificate set includes private signing keys. Back up the platform database
**tagline.db** separately.

Back up all three SQLite databases (lns.sqlite3, join.sqlite3, and tagline.db)
with SQLite's online backup API or **.backup** command. Do not copy live
database files directly while SQLite is writing them. Back up the LNS operator
key, Station CA key and certificate, gateway client key and certificate, and
certificate map with the database snapshot; these files are needed to restore
the RPC relationship and gateway identity.

Upload encrypted snapshots to a private versioned Cloud Storage bucket. Use a
service account limited to that bucket, a retention policy, and a lifecycle
rule. Backups contain operational secrets and gateway credentials, so they
must never be public.

For restore, stop the host and LNS services, restore one consistent snapshot
and its matching key/certificate files, reapply owner and mode settings, then
start LNS followed by the host. Verify **/healthz**, platform login, LNS RPC
connectivity, and gateway reconnects.

## First deployment and upgrade checklist

1. Create the GCP project, enable Compute Engine, set up Terraform state, and
   confirm the project, region, machine type, hostnames, and SSH CIDRs.
2. Apply Terraform to create the network, firewall, static IP, service
   account, VM, and data disk.
3. Point the admin and Station DNS names at the static IP.
4. Install the release, Caddy, systemd units, and protected environment files.
5. Initialize LNS state and start **tagline-lns.socket**,
   **tagline-lns.service**, and **tagline-host.service**.
6. Configure HTTPS for the admin hostname and generate/install the Station
   gateway bundle for the Station hostname.
7. Deploy platform admin functions and verify login, LNS RPC, both gateway
   transports, and tenant function routes.
8. Configure automated database and secret backups; perform a restore test
   before production traffic.

For an application upgrade, take a backup, install the new immutable release,
switch the **current** symlink, and restart both services. Verify health and
gateway reconnection before removing old releases. Rollback by pointing
**current** at the previous release and restarting. Test database compatibility
before rolling back across a schema migration.

## Executable deployment (current)

The repository now contains a working first cut:

- **deploy/gcp/terraform/**: VPC, firewall, static IP, e2-micro Debian 13 VM,
  10 GB data disk at /var/lib/tagline, a logging-only service account, and a
  startup script that adds the tagline user, runtime packages, and 1 GB swap.
  Copy **terraform.tfvars.example** to **terraform.tfvars** and set the values.
  State is local for now.
- **deploy/systemd/**: tagline-lns.socket (UDP 1700), tagline-lns-join,
  tagline-lns (separate Join process; in-process Join requires --dev),
  tagline-host, and tagline-web-proxy (public TCP 8080 forwarded to the
  loopback host on 9080). Extra **lns serve** flags, such as the Station
  options, go in **TAGLINE_LNS_EXTRA_ARGS** in /etc/tagline/lns.env.
- **scripts/build-release-linux.sh**: builds a ReleaseSafe x86_64_v2 tarball
  in a Debian 13 container, so it matches the VM's glibc, OpenSSL, and libzmq.
- **scripts/deploy-gcp.sh**: uploads over SSH, switches **current**, generates
  /etc/tagline/host.env with a random admin password on first run, runs
  **lns init** once, and restarts the units.

    make tagline-gcp-plan tagline-gcp-apply   # infrastructure
    make tagline-release-build                # release tarball
    make tagline-gcp-deploy                   # install and restart
    make tagline-gcp-functions-deploy         # platform admin functions via SSH tunnel

Port 8080 is plain HTTP; put Caddy on 443 before production use.

## Remaining gaps

- Release publishing to a private artifact bucket needs a CI workflow.
- Terraform state should move to a versioned GCS backend.
- Backup upload, retention, alerting, and restore automation need
  implementation.
- A project ID, public admin/Station hostnames, SSH source CIDRs, and expected
  gateway load are needed to finalize defaults and apply infrastructure.

## References

- [Local Basic Station setup](../basic-station-local.md)
- [OCaml UDP systemd socket unit](https://github.com/tagline-iot/tagline-lns/blob/main/tagline-lns/deploy/systemd/lorawan-udp.socket)
- [OCaml UDP systemd service template](https://github.com/tagline-iot/tagline-lns/blob/main/tagline-lns/deploy/systemd/lorawan-udp%40.service)
- [Google Cloud Terraform Compute instance resource](https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/compute_instance)
