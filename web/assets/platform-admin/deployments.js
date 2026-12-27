"use strict";

// The table's sections: the API each kind is managed with, what to call one
// item, and its details column.
const deploymentKinds = {
    functions: { api: "functions", noun: "function", details: (item) => triggerText(item) },
    jobs: { api: "workers", noun: "job", details: (item) => jobText(item) },
    workflows: { api: "workflows", noun: "workflow", details: null },
};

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
    if (!response.ok)
        throw new Error(data.message || data.error || `Request failed (${response.status})`);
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

function deploymentButton(cell, kind, item, action, version, label) {
    const button = document.createElement("button");
    button.type = "button";
    button.className = `${action === "remove" ? "button-danger" : "button-secondary"} button-small`;
    button.textContent = label;
    button.setAttribute("aria-label", `${label}: ${item.tenant}/${item.name}`);
    button.addEventListener("click", () => changeDeployment(kind, item, action, version));
    cell.append(button);
}

function deploymentRow(body, kind, item) {
    const row = body.insertRow();
    const { details } = deploymentKinds[kind];
    deploymentCell(row, item.tenant);
    deploymentCell(row, item.name, "deployment-name");
    deploymentCell(row, item.description || "—", "deployment-description");
    if (details) deploymentCell(row, details(item));
    const rolledBack = item.latestVersion > item.version;
    deploymentCell(
        row,
        rolledBack ? `v${item.version} (latest is v${item.latestVersion})` : `v${item.version}`,
    );
    deploymentCell(row, new Date(item.deployedAtMs).toLocaleString());
    const actions = deploymentCell(row, "", "deployment-actions");
    if (item.previousVersion)
        deploymentButton(
            actions,
            kind,
            item,
            "rollback",
            item.previousVersion,
            `Roll back to v${item.previousVersion}`,
        );
    if (rolledBack)
        deploymentButton(
            actions,
            kind,
            item,
            "rollback",
            item.latestVersion,
            `Return to v${item.latestVersion}`,
        );
    // These pages are functions too; removing one would lock everyone out
    // of it until the next deploy.
    if (kind === "functions" && item.tenant === "_default" && item.name.startsWith("platform-"))
        return;
    deploymentButton(actions, kind, item, "remove", null, "Remove");
}

async function loadDeployments() {
    if (!document.querySelector("#deployments")) return;
    try {
        const deployed = await deploymentsApi("/api/deployments");
        for (const kind of Object.keys(deploymentKinds)) {
            const body = document.querySelector(`[data-rows="${kind}"]`);
            // The page may have changed while the list was loading.
            if (!body) return;
            document.querySelector(`[data-count="${kind}"]`).textContent = deployed[kind].length;
            body.replaceChildren();
            deployed[kind].forEach((item) => deploymentRow(body, kind, item));
            if (!deployed[kind].length) {
                const cell = deploymentCell(body.insertRow(), `No ${kind} deployed.`, "empty");
                cell.colSpan = 7;
            }
        }
    } catch (error) {
        deploymentsNotice(error.message, true);
    }
}

async function changeDeployment(kind, item, action, version) {
    const { api, noun } = deploymentKinds[kind];
    const label = `${noun} ${item.tenant}/${item.name}`;
    const question =
        action === "remove"
            ? `Remove ${label} and all its versions? This cannot be undone.`
            : `Switch ${label} from v${item.version} to v${version}?`;
    if (!window.confirm(question)) return;
    const path = `/api/${api}/${encodeURIComponent(item.tenant)}/${encodeURIComponent(item.name)}`;
    const buttons = document.querySelectorAll("#deployments button");
    buttons.forEach((button) => (button.disabled = true));
    try {
        if (action === "remove") {
            await deploymentsApi(path, { method: "DELETE" });
            deploymentsNotice(`Removed ${label}.`);
        } else {
            await deploymentsApi(`${path}/rollback`, {
                method: "POST",
                headers: { "Content-Type": "application/json" },
                body: JSON.stringify({ version }),
            });
            deploymentsNotice(`The ${label} now runs v${version}.`);
        }
    } catch (error) {
        deploymentsNotice(error.message, true);
    }
    buttons.forEach((button) => (button.disabled = false));
    await loadDeployments();
}

loadDeployments();
document.addEventListener("htmx:afterSwap", (event) => {
    if (event.detail?.target?.querySelector("#deployments")) loadDeployments();
});
