"use strict";

const stationCertFiles = [
    ["gateway-ca", "Gateway trust CA", "tc.trust.crt"],
    ["gateway-cert", "Gateway client certificate", "tc.crt"],
    ["gateway-key", "Gateway private key", "tc.key"],
    ["server-cert", "Station server certificate", "station-cert.pem"],
    ["server-key", "Station server private key", "station-key.pem"],
    ["issuing-ca", "Gateway issuing CA", "station-dev-ca.pem"],
    ["issuing-ca-key", "Gateway issuing CA private key", "station-dev-ca-key.pem"],
    ["client-map", "Gateway certificate map", "station-client-map"],
    ["ca-serial", "CA serial file", "station-dev-ca.srl"],
];

async function stationCertApi(path, options = {}) {
    const response = await fetch(path, { credentials: "same-origin", ...options });
    const data = await response.json().catch(() => ({}));
    if (!response.ok)
        throw new Error(data.message || data.error || `Request failed (${response.status})`);
    return data;
}

function stationCertNotice(message, isError = false) {
    const notice = document.querySelector("#station-cert-notice");
    if (!notice) return;
    notice.textContent = message;
    notice.classList.toggle("error", isError);
    notice.hidden = false;
}

async function loadStationCerts() {
    const list = document.querySelector("#station-cert-files");
    if (!list) return;
    try {
        const status = await stationCertApi("/api/lns/station-certificates");
        list.replaceChildren();
        stationCertFiles.forEach(([id, label, filename], index) => {
            const item = document.createElement("div");
            item.className = "file-control";
            const state = status.files?.[index] ? "Available" : "Missing";
            item.innerHTML = `<span></span><a class="run-button" href="/api/lns/station-certificates?file=${encodeURIComponent(id)}" download="${filename}">Download ${filename}</a>`;
            item.querySelector("span").textContent = `${label} · ${state}`;
            item.querySelector("a").ariaDisabled = String(!status.files?.[index]);
            if (!status.files?.[index]) item.querySelector("a").removeAttribute("href");
            list.append(item);
        });
    } catch (error) {
        list.textContent = error.message;
    }
}

document.addEventListener("submit", async (event) => {
    const form = event.target.closest("#station-cert-form");
    if (!form) return;
    event.preventDefault();
    const button = form.querySelector("#station-cert-submit");
    button.disabled = true;
    button.textContent = "Generating…";
    try {
        const values = new FormData(form);
        const data = await stationCertApi("/api/lns/station-certificates", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({
                host: values.get("host").trim(),
                gateway_eui: values.get("gateway_eui").trim().toLowerCase(),
                regenerate: values.has("regenerate"),
            }),
        });
        stationCertNotice(
            `Certificates generated for ${data.host}. Restart the LNS to load the server certificate. Download and install the gateway certificate files.`,
        );
        await loadStationCerts();
    } catch (error) {
        stationCertNotice(error.message, true);
    } finally {
        button.disabled = false;
        button.textContent = "Generate certificates";
    }
});

if (document.querySelector("#station-cert-files")) loadStationCerts();
document.addEventListener("htmx:afterSwap", (event) => {
    if (event.detail?.target?.querySelector("#station-cert-files")) loadStationCerts();
});
