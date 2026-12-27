"use strict";

// The Deployments and Cron jobs pages. Each table on a page names its kind in
// `data-rows`: the API it is managed with, what to call one item, its rows
// in the reply of /api/deployments, and the cells between the description and
// the version.
const deploymentKinds = {
    functions: {
        api: "functions",
        noun: "function",
        rows: (deployed) => deployed.functions,
        details: (item) => [triggerText(item)],
    },
    jobs: {
        api: "workers",
        noun: "job",
        rows: (deployed) => deployed.jobs,
        details: (item) => [jobText(item)],
    },
    workflows: {
        api: "workflows",
        noun: "workflow",
        rows: (deployed) => deployed.workflows,
        details: () => [],
    },
    "cron-jobs": {
        api: "workers",
        noun: "cron job",
        rows: (deployed) => deployed.jobs.filter((job) => job.source?.type === "cron"),
        details: (item) => [
            item.function,
            item.source.schedule,
            cronState(item),
            item.status?.nextRunAtMs ? localTime(item.status.nextRunAtMs) : "—",
            item.status?.lastMessageAtMs
                ? localTime(item.status.lastMessageAtMs)
                : "Not since last start",
        ],
    },
};

// The last reply of /api/deployments.
let currentDeployments = { functions: [], jobs: [], workflows: [] };

function localTime(ms) {
    return new Date(ms).toLocaleString();
}

function cronState(item) {
    if (item.paused) return "Paused";
    const state = item.status?.state;
    if (state === "running" || state === "connecting") return "Active";
    if (state === "throttled") return "Waiting for queued runs";
    if (state === "backoff") return `Failing: ${item.status.lastError || "unknown error"}`;
    return "Stopped";
}

function triggerText(item) {
    const triggers = (item.triggers || []).map((trigger) => {
        if (trigger.type === "http") return trigger.auth === "none" ? "HTTP (public)" : "HTTP";
        if (trigger.type === "schedule") return `every ${trigger.every_seconds} s`;
        if (trigger.type === "document") return `documents: ${trigger.collection}`;
        if (trigger.type === "stream") return `stream: ${trigger.channel}`;
        return trigger.type;
    });
    return triggers.join(", ") || "None";
}

function jobText(item) {
    const source = item.source || {};
    const when =
        source.type === "cron"
            ? `${source.schedule} (UTC)`
            : `${source.type}: ${(source.topics || []).join(", ")}`;
    return `${item.function} · ${when}`;
}

async function deploymentsApi(path, options = {}) {
    const response = await fetch(path, { credentials: "same-origin", ...options });
    const data = await response.json().catch(() => ({}));
    if (!response.ok) {
        const message = data.message || data.error || `Request failed (${response.status})`;
        throw Object.assign(new Error(message), { code: data.error });
    }
    return data;
}

function deploymentsNotice(message, isError = false) {
    const notice = document.querySelector("#deployments-notice");
    if (!notice) return;
    notice.textContent = message;
    notice.classList.toggle("error", isError);
    notice.hidden = false;
}

function deploymentCell(row, text, className) {
    const cell = row.insertCell();
    cell.textContent = text;
    if (className) cell.className = className;
    return cell;
}

function deploymentButton(cell, item, label, onClick, danger = false) {
    const button = document.createElement("button");
    button.type = "button";
    button.className = `${danger ? "button-danger" : "button-secondary"} button-small`;
    button.textContent = label;
    button.setAttribute("aria-label", `${label}: ${item.tenant}/${item.name}`);
    button.addEventListener("click", onClick);
    cell.append(button);
}

function deploymentRow(body, kind, item) {
    const row = body.insertRow();
    deploymentCell(row, item.tenant);
    deploymentCell(row, item.name, "deployment-name");
    deploymentCell(row, item.description || "—", "deployment-description");
    deploymentKinds[kind].details(item).forEach((text) => deploymentCell(row, text));
    const rolledBack = item.latestVersion > item.version;
    deploymentCell(
        row,
        rolledBack ? `v${item.version} (latest is v${item.latestVersion})` : `v${item.version}`,
    );
    deploymentCell(row, localTime(item.deployedAtMs));
    const actions = deploymentCell(row, "", "deployment-actions");
    if (kind === "cron-jobs") {
        deploymentButton(actions, item, "Edit", () => editCronJob(item));
        deploymentButton(actions, item, item.paused ? "Resume" : "Pause", () =>
            pauseCronJob(item, !item.paused),
        );
    }
    if (item.previousVersion)
        deploymentButton(actions, item, `Roll back to v${item.previousVersion}`, () =>
            switchVersion(kind, item, item.previousVersion),
        );
    if (rolledBack)
        deploymentButton(actions, item, `Return to v${item.latestVersion}`, () =>
            switchVersion(kind, item, item.latestVersion),
        );
    // These pages are functions too; removing one would lock everyone out
    // of it until the next deploy.
    if (kind === "functions" && isPlatformPage(item)) return;
    deploymentButton(actions, item, "Remove", () => removeDeployment(kind, item), true);
}

function isPlatformPage(item) {
    return item.tenant === "_default" && item.name.startsWith("platform-");
}

async function loadDeployments() {
    if (!document.querySelector("[data-deployments]")) return;
    try {
        currentDeployments = await deploymentsApi("/api/deployments");
    } catch (error) {
        deploymentsNotice(error.message, true);
        return;
    }
    // The page may have changed while the list was loading.
    for (const body of document.querySelectorAll("[data-rows]")) {
        const kind = body.dataset.rows;
        const items = deploymentKinds[kind].rows(currentDeployments);
        document.querySelector(`[data-count="${kind}"]`).textContent = items.length;
        body.replaceChildren();
        items.forEach((item) => deploymentRow(body, kind, item));
        if (!items.length) {
            const noun = deploymentKinds[kind].noun;
            deploymentCell(body.insertRow(), `No ${noun}s deployed.`, "empty").colSpan = 11;
        }
    }
    fillCronForm();
}

function deploymentPath(api, tenant, name) {
    return `/api/${api}/${encodeURIComponent(tenant)}/${encodeURIComponent(name)}`;
}

function jsonBody(method, value) {
    return {
        method,
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(value),
    };
}

// Run a change with the page's buttons disabled, say how it went, and show
// the new state. Returns whether it succeeded.
async function changeDeployments(change, done) {
    const buttons = document.querySelectorAll("[data-deployments] button");
    buttons.forEach((button) => (button.disabled = true));
    let succeeded = false;
    try {
        await change();
        deploymentsNotice(done);
        succeeded = true;
    } catch (error) {
        deploymentsNotice(error.message, true);
    }
    buttons.forEach((button) => (button.disabled = false));
    await loadDeployments();
    return succeeded;
}

async function removeDeployment(kind, item) {
    const { api, noun } = deploymentKinds[kind];
    const label = `${noun} ${item.tenant}/${item.name}`;
    if (!window.confirm(`Remove ${label} and all its versions? This cannot be undone.`)) return;
    const removed = await changeDeployments(
        () => deploymentsApi(deploymentPath(api, item.tenant, item.name), { method: "DELETE" }),
        `Removed ${label}.`,
    );
    if (removed && kind === "cron-jobs") resetCronForm();
}

async function switchVersion(kind, item, version) {
    const { api, noun } = deploymentKinds[kind];
    const label = `${noun} ${item.tenant}/${item.name}`;
    if (!window.confirm(`Switch ${label} from v${item.version} to v${version}?`)) return;
    const switched = await changeDeployments(
        () =>
            deploymentsApi(
                `${deploymentPath(api, item.tenant, item.name)}/rollback`,
                jsonBody("POST", { version }),
            ),
        `The ${label} now runs v${version}.`,
    );
    if (switched && kind === "cron-jobs") resetCronForm();
}

// Cron jobs

async function pauseCronJob(item, pause) {
    await changeDeployments(
        () =>
            deploymentsApi(
                `${deploymentPath("workers", item.tenant, item.name)}/${pause ? "pause" : "resume"}`,
                { method: "POST" },
            ),
        `The cron job ${item.tenant}/${item.name} is ${pause ? "paused" : "active again"}.`,
    );
}

function setOptions(select, values) {
    const selected = select.value;
    select.replaceChildren(...values.map((value) => new Option(value, value)));
    if (values.includes(selected)) select.value = selected;
}

// Offer the tenants that have functions, and the chosen tenant's functions.
function fillCronForm() {
    const form = document.querySelector("#cron-form");
    if (!form) return;
    const functions = currentDeployments.functions.filter((item) => !isPlatformPage(item));
    const { tenant, function: target } = form.elements;
    setOptions(tenant, [...new Set(functions.map((item) => item.tenant))]);
    setOptions(
        target,
        functions.filter((item) => item.tenant === tenant.value).map((item) => item.name),
    );
    form.querySelector("[type=submit]").disabled = !functions.length;
    document.querySelector("#cron-no-functions").hidden = functions.length > 0;
}

function resetCronForm() {
    const form = document.querySelector("#cron-form");
    if (!form) return;
    form.reset();
    delete form.dataset.editing;
    form.elements.tenant.disabled = false;
    form.elements.name.readOnly = false;
    document.querySelector("#cron-form-title").textContent = "Add cron job";
    form.querySelector("[type=submit]").textContent = "Add cron job";
    form.querySelector("[data-cancel]").hidden = true;
    fillCronForm();
}

function editCronJob(item) {
    const form = document.querySelector("#cron-form");
    const { tenant, name, function: target, schedule, description } = form.elements;
    form.dataset.editing = "true";
    tenant.value = item.tenant;
    tenant.disabled = true;
    fillCronForm();
    name.value = item.name;
    name.readOnly = true;
    target.value = item.function;
    schedule.value = item.source.schedule;
    description.value = item.description;
    document.querySelector("#cron-form-title").textContent = `Edit ${item.tenant}/${item.name}`;
    form.querySelector("[type=submit]").textContent = "Save";
    form.querySelector("[data-cancel]").hidden = false;
    form.scrollIntoView({ block: "center" });
    schedule.focus();
}

async function saveCronJob(form) {
    const fields = form.elements;
    const tenant = fields.tenant.value;
    const name = fields.name.value.trim();
    const editing = Boolean(form.dataset.editing);
    const path = deploymentPath("workers", tenant, name);
    const saved = await changeDeployments(
        async () => {
            let spec = {};
            if (editing) {
                // Keep the settings this form does not show.
                ({ spec } = await deploymentsApi(path));
            } else {
                // Saving over a job would replace it.
                const { jobs } = await deploymentsApi("/api/deployments");
                if (jobs.some((job) => job.tenant === tenant && job.name === name))
                    throw new Error(`${tenant} already has a job named ${name}.`);
            }
            await deploymentsApi(
                path,
                jsonBody("PUT", {
                    ...spec,
                    function: fields.function.value,
                    source: { type: "cron", schedule: fields.schedule.value.trim() },
                    description: fields.description.value.trim(),
                }),
            ).catch((error) => {
                // The form sends a valid spec apart from the schedule.
                if (error.code !== "invalid_spec") throw error;
                throw new Error(
                    "The schedule is not valid. Use five fields (minute hour day month weekday), such as 0 6 * * mon-fri, or a macro such as @daily.",
                );
            });
        },
        `${editing ? "Saved" : "Added"} cron job ${tenant}/${name}.`,
    );
    if (saved) resetCronForm();
}

document.addEventListener("submit", (event) => {
    if (event.target.id !== "cron-form") return;
    event.preventDefault();
    saveCronJob(event.target);
});
document.addEventListener("change", (event) => {
    if (event.target.matches("#cron-form [name=tenant]")) fillCronForm();
});
document.addEventListener("click", (event) => {
    if (event.target.matches("#cron-form [data-cancel]")) resetCronForm();
});

loadDeployments();
document.addEventListener("htmx:afterSwap", (event) => {
    if (event.detail?.target?.querySelector("[data-deployments]")) loadDeployments();
});
