// @tagline-function tenant=_default name=platform-deployments
import { Router } from "tagline:http";
import { html } from "tagline:html";
import { renderPage } from "./shared/layout.js";

const app = new Router();

const sections = [
    { id: "functions", title: "Functions", details: "Triggers" },
    { id: "jobs", title: "Jobs", details: "Runs" },
    { id: "workflows", title: "Workflows", details: null },
];

app.get("/", (req, res) => {
    const content = html`<div class="page-heading">
            <div>
                <p class="eyebrow">DEPLOYED CODE</p>
                <h2>Functions, jobs and workflows</h2>
                <p class="muted">
                    See what every tenant runs, return to an earlier version, or remove it.
                </p>
            </div>
        </div>
        <div id="deployments-notice" class="notice" role="status" hidden></div>
        <div data-deployments>
            ${sections.map(
                (section) =>
                    html`<section class="panel deployments-panel">
                        <div class="panel-heading">
                            <h3>${section.title}</h3>
                            <span class="count" data-count="${section.id}">…</span>
                        </div>
                        <div class="table-scroll">
                            <table class="deployments-table" aria-label="${section.title}">
                                <thead>
                                    <tr>
                                        <th scope="col">Tenant</th>
                                        <th scope="col">Name</th>
                                        <th scope="col">Description</th>
                                        ${section.details ? html`<th scope="col">${section.details}</th>` : ""}
                                        <th scope="col">Version</th>
                                        <th scope="col">Deployed</th>
                                        <th scope="col">Actions</th>
                                    </tr>
                                </thead>
                                <tbody data-rows="${section.id}">
                                    <tr>
                                        <td class="empty" colspan="7">Loading…</td>
                                    </tr>
                                </tbody>
                            </table>
                        </div>
                    </section>`,
            )}
        </div>`;
    return renderPage(req, res, { title: "Deployments", activeId: "deployments", content });
});

export const handler = app.handler();
