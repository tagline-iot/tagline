import { Router } from "tagline:http";
import { html, hx } from "tagline:html";
import { renderPage } from "./shared/layout.js";

const app = new Router();

function tenantConsole(selectedTenant = "") {
    return html`<div id="platform-console" data-selected-tenant="${selectedTenant}">
        <div class="page-heading">
            <div>
                <p class="eyebrow">LNS PLATFORM</p>
                <h2>Tenant management</h2>
                <p class="muted">Review tenants, gateways, devices, and transport settings.</p>
            </div>
            <button
                class="button-secondary"
                ${hx({ get: "/fn/_default/platform-tenants/", target: "#main-content" })}
            >
                Refresh
            </button>
        </div>
        <div id="notice" class="notice" role="status" hidden></div>
        <div class="panel-grid tenant-layout grid grid-cols-1 gap-4 xl:grid-cols-2">
            <section class="panel">
                <div class="panel-heading">
                    <h3>Tenants</h3>
                    <span id="tenant-count" class="count">—</span>
                </div>
                <div id="tenants" class="tenant-list"><p class="empty">Loading tenants…</p></div>
            </section>
            <section class="panel">
                <div class="panel-heading"><h3 id="selected-title">Select a tenant</h3></div>
                <div id="inventory" class="inventory">
                    <p class="empty">Choose a tenant to view its gateways and devices.</p>
                </div>
            </section>
        </div>
    </div>`;
}

app.get("/", (req, res) =>
    renderPage(req, res, {
        title: "Tenants",
        activeId: "tenants",
        content: tenantConsole(),
    }),
);

app.get("/:tenant", (req, res) =>
    renderPage(req, res, {
        title: req.params.tenant,
        activeId: "tenants",
        content: tenantConsole(req.params.tenant),
    }),
);

export const handler = app.handler();
