"use strict";

const $ = (selector) => document.querySelector(selector);
let selectedTenant = null;

const shell = $(".admin-shell");
const sidebarToggle = $("#sidebar-toggle");
const sidebarBackdrop = $("#sidebar-backdrop");
const logoutButton = $("#logout");

logoutButton?.addEventListener("click", async () => {
    logoutButton.disabled = true;
    logoutButton.textContent = "Signing out…";
    try {
        await fetch("/api/auth/logout", { method: "POST", credentials: "same-origin" });
    } finally {
        window.location.replace("/login");
    }
});

function syncSidebarState() {
    if (!shell || !sidebarToggle) return;
    const desktop = window.matchMedia("(min-width: 1024px)").matches;
    const isExpanded = desktop
        ? !shell.classList.contains("sidebar-collapsed")
        : shell.classList.contains("sidebar-open");
    sidebarToggle.setAttribute("aria-expanded", String(isExpanded));
    if (sidebarBackdrop) sidebarBackdrop.hidden = desktop || !isExpanded;
}

function closeMobileSidebar() {
    if (!shell || window.matchMedia("(min-width: 1024px)").matches) return;
    shell.classList.remove("sidebar-open");
    syncSidebarState();
}

if (shell && sidebarToggle) {
    sidebarToggle.addEventListener("click", () => {
        if (window.matchMedia("(min-width: 1024px)").matches) {
            shell.classList.toggle("sidebar-collapsed");
        } else {
            shell.classList.toggle("sidebar-open");
        }
        syncSidebarState();
    });
    sidebarBackdrop?.addEventListener("click", closeMobileSidebar);
    document.addEventListener("keydown", (event) => {
        if (event.key === "Escape") closeMobileSidebar();
    });
    window.addEventListener("resize", syncSidebarState);
    syncSidebarState();
}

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
        ? "Sign in with platform administrator credentials to use tenant management."
        : error.message;
    notice.hidden = false;
}

function rows(data) {
    if (Array.isArray(data)) return data;
    for (const value of Object.values(data || {})) if (Array.isArray(value)) return value;
    return [];
}

function identity(item) {
    return (
        item.tenant_id ||
        item.tenantId ||
        item.id ||
        item.name ||
        item.dev_eui ||
        item.devEui ||
        item.gateway_id ||
        item.gatewayId ||
        "Unnamed"
    );
}

async function loadTenants() {
    const tenantList = $("#tenants");
    if (!tenantList) return;
    try {
        let data;
        try {
            data = await api("/api/lns/tenants");
        } catch {
            data = await api("/fn/_default/lns-admin-api/tenants");
        }
        const tenants = rows(data);
        const count = $("#tenant-count");
        if (count) count.textContent = String(tenants.length);
        tenantList.replaceChildren();
        if (!tenants.length) {
            tenantList.innerHTML = '<div class="empty">No tenants found.</div>';
            return;
        }
        for (const tenant of tenants) {
            const name = identity(tenant);
            const button = document.createElement("button");
            button.className = `tenant${name === selectedTenant ? " active" : ""}`;
            button.innerHTML =
                '<span class="tenant-mark"></span><span class="tenant-name"></span><span class="chev">›</span>';
            button.querySelector(".tenant-name").textContent = name;
            button.addEventListener("click", () => selectTenant(name));
            tenantList.append(button);
        }
        const requestedTenant = $("#platform-console")?.dataset.selectedTenant;
        if (requestedTenant) selectedTenant = requestedTenant;
        const selected = tenants.find((tenant) => identity(tenant) === selectedTenant);
        selectTenant(identity(selected ?? tenants[0]));
    } catch (error) {
        showError(error);
        tenantList.innerHTML = '<div class="empty">Tenant list is unavailable.</div>';
    }
}

async function selectTenant(name) {
    const tenantList = $("#tenants");
    const inventory = $("#inventory");
    if (!tenantList || !inventory) return;
    selectedTenant = name;
    $("#selected-title").textContent = name;
    for (const button of tenantList.querySelectorAll(".tenant"))
        button.classList.toggle(
            "active",
            button.querySelector(".tenant-name").textContent === name,
        );
    inventory.innerHTML = '<div class="empty">Loading inventory…</div>';
    try {
        const safeTenant = encodeURIComponent(name);
        const [gateways, devices] = await Promise.all([
            api(`/api/lns/tenants/${safeTenant}/gateways`),
            api(`/api/lns/tenants/${safeTenant}/devices`),
        ]);
        const gatewayRows = rows(gateways);
        inventory.replaceChildren(
            renderBox("Gateways", gatewayRows),
            renderBox("Devices", rows(devices)),
            renderTransportControl(name, gatewayRows),
        );
    } catch (error) {
        inventory.innerHTML = `<div class="empty">${escapeHtml(error.message)}</div>`;
    }
}

function renderTransportControl(tenant, gateways) {
    const box = document.createElement("section");
    box.className = "inventory-box transport-control";
    const values = gateways.map((gateway) => String(gateway.transport ?? "").toUpperCase());
    const station = (value) => value === "BASIC_STATION" || value === "2";
    const udp = (value) => value === "SEMTECH_UDP" || value === "1";
    const allStation = values.length > 0 && values.every(station);
    const allUdp = values.length > 0 && values.every(udp);
    const heading = document.createElement("h3");
    heading.textContent = "Gateway transport";
    const content = document.createElement("div");
    content.className = "transport-content";
    const state = document.createElement("span");
    state.className = "transport-state";
    state.textContent = allStation
        ? "Basic Station"
        : allUdp
          ? "Semtech UDP"
          : values.length
            ? "Mixed transports"
            : "No gateways";
    const button = document.createElement("button");
    button.className = "transport-toggle";
    const target = allStation ? "SEMTECH_UDP" : "BASIC_STATION";
    button.textContent =
        target === "BASIC_STATION" ? "Switch all to Basic Station" : "Switch all to UDP";
    button.disabled = !values.length;
    const note = document.createElement("small");
    note.textContent =
        "Applies to every gateway in this tenant. Basic Station also requires the LNS Station listener, TLS and gateway credentials.";
    button.addEventListener("click", async () => {
        button.disabled = true;
        button.textContent = "Updating gateways…";
        $("#notice").hidden = true;
        try {
            await api(`/api/lns/tenants/${encodeURIComponent(tenant)}/transport`, {
                method: "PUT",
                headers: { "content-type": "application/json" },
                body: JSON.stringify({ transport: target }),
            });
            await selectTenant(tenant);
        } catch (error) {
            showError(error);
            button.disabled = false;
            button.textContent = "Retry: " + (target === "BASIC_STATION" ? "Basic Station" : "UDP");
        }
    });
    content.append(state, button, note);
    box.append(heading, content);
    return box;
}

function renderBox(title, items) {
    const box = document.createElement("section");
    box.className = "inventory-box";
    const heading = document.createElement("h3");
    heading.textContent = `${title} · ${items.length}`;
    box.append(heading);
    if (!items.length) {
        const empty = document.createElement("div");
        empty.className = "inventory-item";
        empty.textContent = `No ${title.toLowerCase()} registered`;
        box.append(empty);
    }
    for (const item of items) {
        const row = document.createElement("div");
        row.className = "inventory-item";
        row.textContent = typeof item === "string" ? item : identity(item);
        box.append(row);
    }
    return box;
}

function escapeHtml(text) {
    return String(text).replace(
        /[&<>"']/g,
        (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c],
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

document.addEventListener("click", (event) => {
    if (event.target.closest(".nav-link")) closeMobileSidebar();
    if (!event.target.closest("#refresh")) return;
    const notice = $("#notice");
    if (notice) notice.hidden = true;
    loadTenants();
});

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
        job.innerHTML = `<strong>Migration staged · ${escapeHtml(data.id)}</strong><br>Validation passed. Review the import and start it when ready.${stationNote}<br><button class="run-button" type="button">Start migration</button>`;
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
        job.innerHTML = `<strong>Migration running · ${escapeHtml(id)}</strong><br>Tenant, gateway and device records are being imported. This page will refresh the tenant list in a moment.`;
        if ($("#tenants")) window.setTimeout(loadTenants, 2000);
    } catch (error) {
        showError(error);
        button.disabled = false;
        button.textContent = "Retry start";
    }
}

if ($("#tenants")) loadTenants();

document.addEventListener("htmx:afterSwap", (event) => {
    if (event.detail?.target?.querySelector("#tenants")) loadTenants();
});
