// Tenant dashboard for points published by lns-payload-stream.js. Sign in with
// the tenant ID and the tenant secret dashboard-password.
import { Router, basicAuth } from "tagline:http";
import { html, page, raw } from "tagline:html";
import { streamToken } from "tagline:events";
import { Client } from "tagline:lns";
import { timingSafeEqual, utf8Encode } from "tagline:crypto";
import { secrets } from "tagline:secrets";
import { log } from "tagline:log";
import { kv } from "tagline:data";

const app = new Router();
const defaultMetricPaths = {
    temperature: {
        path: "temperature_c",
        offset: 3,
        width: 2,
        signed: true,
        scale: 0.01,
        unit: "Cel",
    },
    humidity: { path: "humidity_percent", offset: 20, width: 2, scale: 0.01, unit: "%" },
    weight: { path: "weight_g", offset: 16, width: 4, unit: "g" },
};

function validMapping(mapping) {
    if (!mapping || typeof mapping !== "object" || Array.isArray(mapping)) return false;
    const entries = Object.entries(mapping);
    if (entries.length === 0 || entries.length > 32) return false;
    return entries.every(([name, config]) => {
        if (
            !/^[a-zA-Z][a-zA-Z0-9_-]{0,31}$/.test(name) ||
            !config ||
            typeof config !== "object" ||
            Array.isArray(config)
        )
            return false;
        const paths = config.paths ?? (config.path ? [config.path] : []);
        if (
            !Array.isArray(paths) ||
            paths.length === 0 ||
            paths.length > 16 ||
            paths.some((path) => typeof path !== "string" || path.length > 256)
        )
            return false;
        if (
            config.offset !== undefined &&
            (!Number.isInteger(config.offset) || config.offset < 0 || config.offset > 255)
        )
            return false;
        if (
            config.width !== undefined &&
            (!Number.isInteger(config.width) || config.width < 1 || config.width > 6)
        )
            return false;
        if ((config.offset === undefined) !== (config.width === undefined)) return false;
        if (
            config.scale !== undefined &&
            (typeof config.scale !== "number" || !Number.isFinite(config.scale))
        )
            return false;
        return (
            config.unit === undefined ||
            (typeof config.unit === "string" && config.unit.length <= 32)
        );
    });
}
const dashboardAuth = basicAuth({
    realm: "LNS payload dashboard",
    verify: async (username, password, req) => {
        const { tenant } = req.context;
        if (username !== tenant) return false;
        const expected = await secrets.require("dashboard-password");
        return timingSafeEqual(utf8Encode(password), utf8Encode(expected))
            ? { tenant }
            : false;
    },
});

app.post("/mapping", dashboardAuth, async (req) => {
    const mapping = req.body?.mapping;
    if (!validMapping(mapping))
        return { statusCode: 400, body: { error: "invalid metric mapping" } };
    await kv.put("lns-payload-mapping", mapping);
    return { statusCode: 200, body: { saved: true } };
});

app.get("/", dashboardAuth, async (req) => {
    const savedMapping = await kv.get("lns-payload-mapping");
    const mapping = validMapping(savedMapping) ? savedMapping : defaultMetricPaths;
    const lns = new Client();
    // The host currently uses one multiplexed RPC connection; issue calls in
    // order so two first-page reads cannot race on the same connection.
    let gatewayResult, deviceResult;
    try {
        gatewayResult = {
            status: "fulfilled",
            value: await lns.gateways.fetchPage("listGateways", { pageSize: 100 }),
        };
    } catch (reason) {
        gatewayResult = { status: "rejected", reason };
    }
    try {
        deviceResult = {
            status: "fulfilled",
            value: await lns.devices.fetchPage("listDevices", { pageSize: 100 }),
        };
    } catch (reason) {
        deviceResult = { status: "rejected", reason };
    }
    if (deviceResult.status === "rejected")
        log.warn("LNS device inventory request failed", { message: String(deviceResult.reason) });
    const gatewayPage = gatewayResult.status === "fulfilled" ? gatewayResult.value : null;
    const devicePage = deviceResult.status === "fulfilled" ? deviceResult.value : null;
    const gateways = gatewayPage?.gateways ?? [];
    const devices = devicePage?.devices ?? [];
    const knownDeviceIds = devices.map((device) => device.dev_eui);
    const token = streamToken("lns-payload", { ttlSeconds: 3600 });
    const streamUrl = `/stream/${encodeURIComponent(req.context.tenant)}/lns-payload?token=${encodeURIComponent(token)}`;
    const script = `
      const source = new EventSource(${JSON.stringify(streamUrl)});
      const seen = new Set();
      const deviceIds = new Set(${JSON.stringify(knownDeviceIds)});
      function noteDevice(eui) {
        if (!eui || deviceIds.has(eui)) return;
        deviceIds.add(eui);
        const item = document.createElement("li"); item.textContent = eui;
        document.querySelector("#devices-list").append(item);
        document.querySelector("#devices-count").textContent = ${JSON.stringify(deviceResult.status === "fulfilled" ? "Devices" : "Active devices")} + " · " + deviceIds.size;
      }
      const series = Object.create(null);
      const initialMapping = ${JSON.stringify(mapping).replace(/</g, "\\u003c")};
      function ensureWidget(name, config = {}) {
        if (!/^[a-zA-Z][a-zA-Z0-9_-]{0,31}$/.test(name)) return;
        if (series[name]) {
          const schema = document.querySelector('[data-schema-for="' + name + '"]');
          if (schema) schema.textContent = "Schema path: " + ((config.paths ?? (config.path ? [config.path] : [])).join(", ") || "discovered from payload");
          return;
        }
        series[name] = [];
        const card = document.createElement("article");
        const title = document.createElement("h2"); title.textContent = name;
        const schema = document.createElement("small");
        schema.dataset.schemaFor = name;
        schema.textContent = "Schema path: " + ((config.paths ?? (config.path ? [config.path] : [])).join(", ") || "discovered from payload");
        const canvas = document.createElement("canvas"); canvas.width = 360; canvas.height = 180; canvas.dataset.metric = name; canvas.id = "chart-" + name; canvas.setAttribute("aria-label", name + " chart");
        card.append(title, schema, canvas);
        document.querySelector("#charts").append(card);
      }
      for (const [name, config] of Object.entries(initialMapping)) ensureWidget(name, config);
      function applyMapping(mapping) {
        document.querySelector("#charts").replaceChildren();
        for (const name of Object.keys(series)) delete series[name];
        for (const [name, config] of Object.entries(mapping)) ensureWidget(name, config);
      }
      source.addEventListener("point", (message) => {
        const point = JSON.parse(message.data);
        noteDevice(point.deviceEui);
        if (point.eventId && seen.has(point.eventId)) return;
        if (point.eventId) { seen.add(point.eventId); if (seen.size > 512) seen.delete(seen.values().next().value); }
        for (const [name, item] of Object.entries(point.metrics ?? {})) {
          if (typeof item.value !== "number") continue;
          ensureWidget(name, { path: item.path });
          if (!series[name]) continue;
          series[name].push({ value: item.value, at: point.receivedAtMs });
          if (series[name].length > 60) series[name].shift();
          draw(name);
        }
        document.querySelector("#device").textContent = point.deviceEui ?? "—";
        document.querySelector("#updated").textContent = new Date(point.receivedAtMs ?? Date.now()).toLocaleTimeString();
      });
      function draw(name) {
        const canvas = document.getElementById("chart-" + name);
        if (!canvas) return;
        const ctx = canvas.getContext("2d");
        const values = series[name];
        const width = canvas.width, height = canvas.height, pad = 22;
        ctx.clearRect(0, 0, width, height);
        ctx.strokeStyle = "#d8dee8"; ctx.beginPath(); ctx.moveTo(pad, pad); ctx.lineTo(pad, height-pad); ctx.lineTo(width-pad, height-pad); ctx.stroke();
        if (!values.length) return;
        let min = Math.min(...values.map((p) => p.value)), max = Math.max(...values.map((p) => p.value));
        if (min === max) { min -= 1; max += 1; }
        let hash = 0; for (const character of name) hash = (hash * 31 + character.charCodeAt(0)) | 0;
        ctx.strokeStyle = "hsl(" + (Math.abs(hash) % 360) + " 58% 42%)"; ctx.lineWidth = 2; ctx.beginPath();
        values.forEach((point, index) => {
          const x = pad + index * (width - 2*pad) / Math.max(1, values.length - 1);
          const y = height - pad - (point.value-min) * (height-2*pad) / (max-min);
          if (index === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
        });
        ctx.stroke();
      }
      source.onerror = () => { document.querySelector("#connection").textContent = "reconnecting…"; };
      source.onopen = () => { document.querySelector("#connection").textContent = "live"; };
      const editor = document.querySelector("#mapping-editor");
      const highlight = document.querySelector("#mapping-highlight");
      const preview = document.querySelector("#mapping-preview");
      const status = document.querySelector("#mapping-status");
      function escapeHtml(value) {
        return value.replace(/[&<>]/g, (character) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;" })[character]);
      }
      function highlightJson(source) {
        const tokens = /"(?:\\\\.|[^"\\\\])*"(?=\\s*:)|"(?:\\\\.|[^"\\\\])*"|-?\\b\\d+(?:\\.\\d+)?(?:[eE][+-]?\\d+)?\\b|\\b(?:true|false|null)\\b|[{}\\[\\],:]/g;
        let output = "", cursor = 0, match;
        while ((match = tokens.exec(source))) {
          output += escapeHtml(source.slice(cursor, match.index));
          const token = match[0];
          let kind = "json-punctuation";
          if (token.startsWith('"')) kind = source.slice(match.index + token.length).trimStart().startsWith(":") ? "json-key" : "json-string";
          else if (/^-?\\d/.test(token)) kind = "json-number";
          else if (/^(true|false|null)$/.test(token)) kind = "json-literal";
          output += '<span class="' + kind + '">' + escapeHtml(token) + "</span>";
          cursor = match.index + token.length;
        }
        return output + escapeHtml(source.slice(cursor)) + "\\n";
      }
      function updatePreview() {
        highlight.innerHTML = highlightJson(editor.value);
        try { preview.textContent = JSON.stringify(JSON.parse(editor.value), null, 2); status.textContent = "Valid JSON"; status.dataset.state = "valid"; }
        catch { preview.textContent = "Fix JSON syntax to see a formatted preview."; status.textContent = "Invalid JSON"; status.dataset.state = "invalid"; }
      }
      editor.addEventListener("input", updatePreview);
      editor.addEventListener("scroll", () => { highlight.scrollTop = editor.scrollTop; highlight.scrollLeft = editor.scrollLeft; });
      document.querySelector("#mapping-save").addEventListener("click", async () => {
        let mapping;
        try { mapping = JSON.parse(editor.value); } catch { status.textContent = "Invalid JSON"; return; }
        status.textContent = "Saving…";
        try {
          const response = await fetch("/mapping", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ mapping }) });
          const result = await response.json();
          status.textContent = response.ok ? "Saved to tenant database" : (result.error ?? "Save failed");
          if (response.ok) applyMapping(mapping);
        } catch { status.textContent = "Save failed"; }
      });
      updatePreview();
    `;
    return page(
        {
            title: "LNS payload dashboard",
            head: html`<style>
                :root {
                    color-scheme: light;
                    font: 16px system-ui;
                    color: #172033;
                    background: #f5f7fb;
                }
                body {
                    max-width: 960px;
                    margin: 2rem auto;
                    padding: 0 1rem;
                }
                header {
                    display: flex;
                    justify-content: space-between;
                    align-items: baseline;
                }
                .grid {
                    display: grid;
                    grid-template-columns: repeat(auto-fit, minmax(260px, 1fr));
                    gap: 1rem;
                }
                article {
                    background: white;
                    border: 1px solid #dfe5ee;
                    border-radius: 12px;
                    padding: 1rem;
                }
                canvas {
                    width: 100%;
                    height: 180px;
                }
                small {
                    color: #64748b;
                }
                .inventory {
                    display: grid;
                    grid-template-columns: repeat(auto-fit, minmax(240px, 1fr));
                    gap: 1rem;
                    margin: 1rem 0;
                }
                .inventory article {
                    min-width: 0;
                }
                .inventory ul {
                    margin: 0.5rem 0 0;
                    padding-left: 1.2rem;
                    color: #334155;
                    font-size: 0.9rem;
                }
                .inventory li {
                    margin: 0.3rem 0;
                    overflow-wrap: anywhere;
                }
                textarea,
                pre {
                    box-sizing: border-box;
                    width: 100%;
                    min-height: 260px;
                    padding: 0.8rem;
                    border-radius: 8px;
                    font:
                        13px ui-monospace,
                        monospace;
                }
                .mapping {
                    display: grid;
                    grid-template-columns: repeat(auto-fit, minmax(280px, 1fr));
                    gap: 1rem;
                }
                pre {
                    overflow: auto;
                    background: #f8fafc;
                    border: 1px solid #d5deeb;
                    color: #334155;
                    line-height: 1.55;
                    tab-size: 2;
                    white-space: pre;
                }
                .editor-shell {
                    position: relative;
                    min-height: 260px;
                }
                .editor-shell pre,
                .editor-shell textarea {
                    position: absolute;
                    inset: 0;
                    margin: 0;
                    padding: 0.8rem;
                    overflow: auto;
                    white-space: pre;
                    line-height: 1.55;
                    tab-size: 2;
                }
                .editor-shell pre {
                    pointer-events: none;
                    background: white;
                }
                .editor-shell textarea {
                    resize: vertical;
                    background: transparent;
                    color: transparent;
                    -webkit-text-fill-color: transparent;
                    caret-color: #172033;
                    border: 1px solid transparent;
                }
                .editor-shell:focus-within pre {
                    border-color: #2563eb;
                    box-shadow: 0 0 0 3px #bfdbfe;
                }
                .json-key {
                    color: #7c3aed;
                    font-weight: 650;
                }
                .json-string {
                    color: #15803d;
                }
                .json-number {
                    color: #c2410c;
                }
                .json-literal {
                    color: #0369a1;
                    font-weight: 600;
                }
                .json-punctuation {
                    color: #64748b;
                }
                button {
                    border: 0;
                    border-radius: 8px;
                    padding: 0.65rem 1rem;
                    background: #1d4ed8;
                    color: white;
                    font: 600 0.95rem system-ui;
                    cursor: pointer;
                    transition:
                        background 120ms ease,
                        transform 120ms ease,
                        box-shadow 120ms ease;
                }
                button:hover {
                    background: #1e40af;
                }
                button:active {
                    transform: translateY(1px);
                }
                button:focus-visible {
                    outline: 3px solid #93c5fd;
                    outline-offset: 2px;
                }
                #mapping-status {
                    color: #475569;
                    font-size: 0.9rem;
                }
                #mapping-status[data-state="valid"] {
                    color: #15803d;
                }
                #mapping-status[data-state="invalid"] {
                    color: #b91c1c;
                }
                label {
                    display: block;
                    color: #334155;
                    font-weight: 600;
                }
                @media (prefers-reduced-motion: reduce) {
                    button {
                        transition: none;
                    }
                }
            </style>`,
        },
        html`
            <header>
                <h1>LNS payloads</h1>
                <p>
                    <span id="connection">connecting…</span> · device <span id="device">—</span> ·
                    <span id="updated">—</span>
                </p>
            </header>
            <section class="inventory">
                <article>
                    <h2>
                        Gateways ·
                        ${gatewayResult.status === "fulfilled" ? gateways.length : "unavailable"}
                    </h2>
                    <ul>
                        ${gateways.map((gateway) => html`<li>${gateway.gateway_eui}</li>`)}
                    </ul>
                </article>
                <article>
                    <h2 id="devices-count">
                        ${deviceResult.status === "fulfilled" ? `Devices · ${devices.length}` : "Active devices · 0"}
                    </h2>
                    <ul id="devices-list">
                        ${devices.map((device) => html`<li>${device.dev_eui}</li>`)}
                    </ul>
                    ${deviceResult.status === "rejected" ? html`<small>Showing devices as they appear in the live event stream.</small>` : ""}
                </article>
            </section>
            <section id="charts" class="grid" aria-label="Payload metric charts"></section>
            <section>
                <h2>Payload schema mapping</h2>
                <p>
                    <small
                        >Maps decoded schema paths (with optional raw byte offsets) to chart
                        metrics. Stored in this tenant’s function database.</small
                    >
                </p>
                <div class="mapping">
                    <label for="mapping-editor"
                        >Mapping JSON
                        <div class="editor-shell">
                            <pre id="mapping-highlight" aria-hidden="true"></pre>
                            <textarea
                                id="mapping-editor"
                                spellcheck="false"
                                autocapitalize="off"
                                autocomplete="off"
                            >
${JSON.stringify(mapping, null, 2)}</textarea>
                        </div>
                    </label>
                    <div>
                        <p id="mapping-status" aria-live="polite"></p>
                        <pre id="mapping-preview" aria-label="Formatted JSON preview"></pre>
                    </div>
                </div>
                <button id="mapping-save" type="button">Save mapping</button>
            </section>
            ${raw(`<script>${script}</script>`)}
        `,
    );
});

export const handler = app.handler();
