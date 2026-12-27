// @tagline-function tenant=_default name=platform-cron-jobs
import { Router } from "tagline:http";
import { html } from "tagline:html";
import { renderPage } from "./shared/layout.js";

const app = new Router();

const columns = [
    "Tenant",
    "Name",
    "Description",
    "Function",
    "Schedule (UTC)",
    "State",
    "Next run",
    "Last run",
    "Version",
    "Deployed",
    "Actions",
];

const examples = [
    ["*/15 * * * *", "Every 15 minutes"],
    ["@hourly", "Every hour"],
    ["@daily", "Every day at 00:00"],
    ["0 6 * * mon-fri", "Weekdays at 06:00"],
    ["@weekly", "Every week"],
    ["@monthly", "Every month"],
];

app.get("/", (req, res) => {
    const content = html`<div class="page-heading">
            <div>
                <p class="eyebrow">SCHEDULED CODE</p>
                <h2>Cron jobs</h2>
                <p class="muted">
                    Run a tenant's function on a schedule. Schedules are in UTC; the other times on
                    this page are in your time zone.
                </p>
            </div>
        </div>
        <div id="deployments-notice" class="notice" role="status" hidden></div>
        <div data-deployments>
            <section class="panel tenant-create-panel">
                <h3 id="cron-form-title">Add cron job</h3>
                <p id="cron-no-functions" class="muted" hidden>
                    No tenant has a function yet. Deploy the function a cron job should run first.
                </p>
                <form id="cron-form" class="admin-form" aria-labelledby="cron-form-title">
                    <label>Tenant<select name="tenant" required></select></label>
                    <label>Function<select name="function" required></select></label>
                    <label
                        >Name<input
                            name="name"
                            required
                            pattern="[a-z0-9][a-z0-9_\\-]*"
                            maxlength="64"
                            title="Lowercase letters, digits, - and _, starting with a letter or digit"
                            placeholder="nightly-report"
                    /></label>
                    <label
                        >Schedule (UTC)<input
                            name="schedule"
                            required
                            maxlength="128"
                            list="cron-examples"
                            autocomplete="off"
                            placeholder="0 6 * * mon-fri"
                    /></label>
                    <label
                        >Description<input
                            name="description"
                            maxlength="250"
                            placeholder="Optional"
                    /></label>
                    <div class="cron-form-actions">
                        <button type="submit" disabled>Add cron job</button>
                        <button type="button" class="button-secondary" data-cancel hidden>
                            Cancel
                        </button>
                    </div>
                    <datalist id="cron-examples">
                        ${examples.map(([value, label]) => html`<option value="${value}">${label}</option>`)}
                    </datalist>
                </form>
            </section>
            <section class="panel deployments-panel">
                <div class="panel-heading">
                    <h3>Cron jobs</h3>
                    <span class="count" data-count="cron-jobs">…</span>
                </div>
                <div class="table-scroll">
                    <table class="deployments-table" aria-label="Cron jobs">
                        <thead>
                            <tr>
                                ${columns.map((column) => html`<th scope="col">${column}</th>`)}
                            </tr>
                        </thead>
                        <tbody data-rows="cron-jobs">
                            <tr>
                                <td class="empty" colspan="${columns.length}">Loading…</td>
                            </tr>
                        </tbody>
                    </table>
                </div>
            </section>
        </div>`;
    return renderPage(req, res, { title: "Cron jobs", activeId: "cron-jobs", content });
});

export const handler = app.handler();
