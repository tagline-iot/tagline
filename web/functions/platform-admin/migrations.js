// @tagline-function tenant=_default name=platform-migrations
import { Router } from "tagline:http";
import { html } from "tagline:html";
import { renderPage } from "./shared/layout.js";

const app = new Router();

app.get("/", (req, res) => {
    const content = html`<div class="page-heading">
            <div>
                <p class="eyebrow">TAGLINE LNS IMPORT</p>
                <h2>Migrate a Tagline deployment</h2>
                <p class="muted">
                    Migrate tenant configuration, gateways, devices, and AppKeys from a current Zig
                    based Tagline LNS deployment.
                </p>
            </div>
        </div>
        <div id="notice" class="notice" role="status" hidden></div>
        <section class="panel migration export-panel">
            <h3>Download this deployment for migration</h3>
            <p class="muted">
                Download online SQLite backups and the Basic Station files needed to restore this
                deployment on another LNS version. The database backups include committed WAL data.
            </p>
            <div class="export-links">
                <a
                    class="run-button"
                    href="/api/lns/migrations/download?file=lns"
                    download="lns.sqlite3"
                    >Download LNS database</a
                >
                <a
                    class="run-button"
                    href="/api/lns/migrations/download?file=join"
                    download="join.sqlite3"
                    >Download Join database</a
                >
            </div>
            <h4>Basic Station migration files</h4>
            <div class="export-links">
                <a
                    class="button-secondary"
                    href="/api/lns/station-certificates?file=gateway-ca"
                    download="tc.trust.crt"
                    >Gateway trust CA</a
                >
                <a
                    class="button-secondary"
                    href="/api/lns/station-certificates?file=gateway-cert"
                    download="tc.crt"
                    >Gateway client certificate</a
                >
                <a
                    class="button-secondary"
                    href="/api/lns/station-certificates?file=gateway-key"
                    download="tc.key"
                    >Gateway private key</a
                >
                <a
                    class="button-secondary"
                    href="/api/lns/station-certificates?file=server-cert"
                    download="station-cert.pem"
                    >Station server certificate</a
                >
                <a
                    class="button-secondary"
                    href="/api/lns/station-certificates?file=server-key"
                    download="station-key.pem"
                    >Station server private key</a
                >
                <a
                    class="button-secondary"
                    href="/api/lns/station-certificates?file=issuing-ca"
                    download="station-dev-ca.pem"
                    >Gateway issuing CA</a
                >
                <a
                    class="button-secondary"
                    href="/api/lns/station-certificates?file=issuing-ca-key"
                    download="station-dev-ca-key.pem"
                    >Gateway issuing CA private key</a
                >
                <a
                    class="button-secondary"
                    href="/api/lns/station-certificates?file=client-map"
                    download="station-client-map"
                    >Gateway certificate map</a
                >
                <a
                    class="button-secondary"
                    href="/api/lns/station-certificates?file=ca-serial"
                    download="station-dev-ca.srl"
                    >CA serial file</a
                >
            </div>
            <p class="sensitive-note">
                Database backups and certificate keys contain secrets, including device AppKeys and
                private keys. Store and transfer these files securely. Certificate downloads include
                the server key, gateway issuing CA key, and client map when present.
            </p>
        </section>
        <section class="panel migration">
            <form id="migration-form">
                <div class="file-grid">
                    <label class="file-control"
                        ><span>Tagline LNS SQLite database</span
                        ><input
                            required
                            name="lns_db"
                            type="file"
                            accept=".db,.sqlite,.sqlite3,application/octet-stream"
                    /></label>
                    <label class="file-control"
                        ><span>Matching Tagline Join SQLite database</span
                        ><input
                            required
                            name="join_db"
                            type="file"
                            accept=".db,.sqlite,.sqlite3,application/octet-stream"
                    /></label>
                    <label class="file-control"
                        ><span>Basic Station mTLS certificate map <small>(optional)</small></span
                        ><input
                            id="station-client-map"
                            name="station_client_map"
                            type="file"
                            accept=".map,.txt,text/plain"
                    /></label>
                </div>
                <label class="station-control"
                    ><span>Basic Station gateways <small>(optional)</small></span>
                    <textarea
                        id="station-bearers"
                        rows="3"
                        spellcheck="false"
                        autocomplete="off"
                        placeholder="0011223344556677 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
                    ></textarea>
                    <small
                        >Enter one gateway EUI and its 64-character hex bearer token per
                        line.</small
                    >
                </label>
                <div class="form-foot">
                    <p>
                        AppKeys are read automatically from the matching Join database. The import
                        copies tenant configuration, gateways, devices, and credentials; it does not
                        copy event history, users, API keys, or live session state.
                    </p>
                    <button id="stage-button" type="submit">Validate and stage</button>
                </div>
            </form>
            <div id="job" class="job" hidden></div>
        </section>`;
    return renderPage(req, res, { title: "Migrations", activeId: "migrations", content });
});

export const handler = app.handler();
