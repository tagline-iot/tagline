import { Router } from "tagline:http";
import { html } from "tagline:html";
import { renderPage } from "./shared/layout.js";

const app = new Router();

app.get("/", (req, res) => {
    const content = html`<div class="page-heading">
            <div>
                <p class="eyebrow">LEGACY IMPORT</p>
                <h2>Migrate an LNS deployment</h2>
                <p class="muted">
                    Upload the LNS database, matching Join database, and secure AppKey export.
                </p>
            </div>
        </div>
        <div id="notice" class="notice" role="status" hidden></div>
        <section class="panel migration">
            <form id="migration-form">
                <div class="file-grid">
                    <label class="file-control"
                        ><span>LNS SQLite database</span
                        ><input
                            required
                            name="lns_db"
                            type="file"
                            accept=".db,.sqlite,.sqlite3,application/octet-stream"
                    /></label>
                    <label class="file-control"
                        ><span>Join SQLite database</span
                        ><input
                            required
                            name="join_db"
                            type="file"
                            accept=".db,.sqlite,.sqlite3,application/octet-stream"
                    /></label>
                    <label class="file-control"
                        ><span>AppKey export</span><input required name="app_keys" type="file"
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
                    <p>Files are validated and staged on this platform before import.</p>
                    <button id="stage-button" type="submit">Validate and stage</button>
                </div>
            </form>
            <div id="job" class="job" hidden></div>
        </section>`;
    return renderPage(req, res, { title: "Migrations", activeId: "migrations", content });
});

export const handler = app.handler();
