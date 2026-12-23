import { Router } from "tagline:http";
import { html } from "tagline:html";
import { renderPage } from "./shared/layout.js";

const app = new Router();
app.get("/", (req, res) => {
    const content = html`<div class="page-heading">
            <div>
                <p class="eyebrow">GATEWAY SECURITY</p>
                <h2>Basic Station certificates</h2>
                <p class="muted">Manage the mTLS files used by the Station server and gateway.</p>
            </div>
        </div>
        <div id="station-cert-notice" class="notice" role="status" hidden></div>
        <section class="panel migration">
            <h3>Generate or regenerate</h3>
            <p class="muted">
                Enter the public hostname or IP address from the gateway's WSS URI. The server
                certificate will include it as a subject alternative name.
            </p>
            <form id="station-cert-form">
                <div class="file-grid">
                    <label class="file-control"
                        ><span>Public host</span
                        ><input required name="host" placeholder="tagline.test" autocomplete="url"
                    /></label>
                    <label class="file-control"
                        ><span>Gateway EUI</span
                        ><input
                            required
                            name="gateway_eui"
                            value="a84041ffff24a4b8"
                            pattern="[A-Fa-f0-9]{16}"
                    /></label>
                </div>
                <label class="station-control"
                    ><span
                        ><input type="checkbox" name="regenerate" /> Rotate the CA and regenerate
                        the full certificate set</span
                    ><small
                        >Rotating the CA invalidates every gateway client certificate issued by the
                        current CA. Install the newly downloaded bundle on the gateway.</small
                    ></label
                >
                <div class="form-foot">
                    <p>
                        Certificate generation replaces leaf keys for this gateway. Restart the LNS
                        after generation so it loads the new server certificate.
                    </p>
                    <button id="station-cert-submit" type="submit">Generate certificates</button>
                </div>
            </form>
        </section>
        <section class="panel migration">
            <h3>Download certificate files</h3>
            <p class="muted">
                Install the gateway trust CA, client certificate, and client key in Basic Station.
                Keep private keys secure.
            </p>
            <div id="station-cert-files" class="file-grid">
                <p>Loading certificate inventory…</p>
            </div>
        </section>`;
    return renderPage(req, res, {
        title: "Basic Station",
        activeId: "station-certificates",
        content,
    });
});
export const handler = app.handler();
