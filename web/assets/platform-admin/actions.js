"use strict";

const $ = (selector) => document.querySelector(selector);

async function api(url, options = {}) {
    const response = await fetch(url, { credentials: "same-origin", ...options });
    const body = await response.text();
    let data;
    try {
        data = body ? JSON.parse(body) : {};
    } catch {
        data = { message: body };
    }
    if (!response.ok)
        throw new Error(data.message || data.error || `Request failed (${response.status})`);
    return data;
}

function showError(error) {
    const notice = $("#notice");
    if (!notice) return;
    notice.textContent = error.message.includes("401")
        ? "Sign in with platform administrator credentials to continue."
        : error.message;
    notice.hidden = false;
}

function escapeHtml(text) {
    return String(text).replace(
        /[&<>"']/g,
        (character) =>
            ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[character],
    );
}

async function stationCredentialVerifiers() {
    const rows = $("#station-bearers")
        .value.split(/\r?\n/)
        .map((line) => line.trim())
        .filter(Boolean);
    if (!rows.length) return null;
    if (!globalThis.crypto?.subtle)
        throw new Error(
            "Secure browser crypto is required to prepare Basic Station credentials. Open this console over HTTPS or localhost.",
        );
    const seenEuis = new Set();
    const output = [];
    for (const row of rows) {
        const match = row.match(/^([0-9a-fA-F]{16})\s+([0-9a-fA-F]{64})$/);
        if (!match || /^0+$/.test(match[1]))
            throw new Error(
                "Each Basic Station line must contain a nonzero 16-digit gateway EUI and a 64-digit hex bearer token.",
            );
        const eui = match[1].toLowerCase();
        if (seenEuis.has(eui)) throw new Error(`Duplicate Basic Station gateway EUI: ${eui}`);
        seenEuis.add(eui);
        const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(match[2]));
        const verifier = Array.from(new Uint8Array(digest), (byte) =>
            byte.toString(16).padStart(2, "0"),
        ).join("");
        output.push(`${eui} ${verifier}`);
    }
    return output.join("\n") + "\n";
}

document.addEventListener("submit", async (event) => {
    const form = event.target.closest("#migration-form");
    if (!form) return;
    event.preventDefault();
    const button = $("#stage-button");
    button.disabled = true;
    button.textContent = "Validating…";
    $("#notice").hidden = true;
    const job = $("#job");
    job.hidden = true;
    try {
        const formData = new FormData(form);
        formData.delete("station_credentials");
        formData.delete("station_client_map");
        const stationClientMap = $("#station-client-map").files[0];
        if (stationClientMap?.size) formData.append("station_client_map", stationClientMap);
        const verifiers = await stationCredentialVerifiers();
        if (verifiers)
            formData.append(
                "station_credentials",
                new Blob([verifiers], { type: "text/plain" }),
                "station-credentials.txt",
            );
        const data = await api("/api/lns/migrations", { method: "POST", body: formData });
        $("#station-bearers").value = "";
        job.hidden = false;
        const stationNote = data.station_client_map_path
            ? `<br><strong>Basic Station mTLS:</strong> the uploaded certificate map will mark matching gateways as Basic Station. Configure the running LNS with this map and its issuing CA: <code>${escapeHtml(data.station_client_map_path)}</code>.`
            : data.station_credentials_path
              ? `<br><strong>Basic Station setup:</strong> restart <code>lns serve</code> with <code>--station-credentials ${escapeHtml(data.station_credentials_path)}</code> and the required WSS/TLS options before starting this import.`
              : "<br>All imported gateways will use Semtech UDP.";
        job.innerHTML = `<strong>Import staged · ${escapeHtml(data.id)}</strong><br>Validation passed. Review the supported inventory and start the import when ready.${stationNote}<br><button class="run-button" type="button">Start import</button>`;
        job.querySelector(".run-button").addEventListener("click", () => runMigration(data.id));
    } catch (error) {
        showError(error);
    } finally {
        button.disabled = false;
        button.textContent = "Validate and stage";
    }
});

async function runMigration(id) {
    const job = $("#job");
    const button = job.querySelector(".run-button");
    button.disabled = true;
    button.textContent = "Starting…";
    try {
        await api(`/api/lns/migrations/${encodeURIComponent(id)}/run`, { method: "POST" });
        job.innerHTML = `<strong>Migration running · ${escapeHtml(id)}</strong><br>Tenant, gateway and device records are being imported. Refresh the tenant list to see them after import completes.`;
    } catch (error) {
        showError(error);
        button.disabled = false;
        button.textContent = "Retry start";
    }
}
