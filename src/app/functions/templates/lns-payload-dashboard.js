// Tenant dashboard for points published by lns-payload-stream.js.
import { Router, basicAuth } from "tagline:http";
import { html, page, raw } from "tagline:html";
import { streamToken } from "tagline:events";
import { Client } from "tagline:lns";
import { timingSafeEqual, utf8Encode } from "tagline:crypto";
import { secrets } from "tagline:secrets";
import { log } from "tagline:log";

const app = new Router();
const metrics = ["temperature", "humidity", "weight"];
const dashboardAuth = basicAuth({
    realm: "acme LNS dashboard",
    verify: async (username, password) => {
        if (username !== "acme") return false;
        const expected = await secrets.require("dashboard-password");
        return timingSafeEqual(utf8Encode(password), utf8Encode(expected))
            ? { tenant: "acme" }
            : false;
    },
});

app.get("/", dashboardAuth, async (req) => {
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
        log.warn("LNS device inventory request failed", {
            message: String(deviceResult.reason),
        });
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
      const series = Object.fromEntries(${JSON.stringify(metrics)}.map((name) => [name, []]));
      const colors = { temperature: "#e76f51", humidity: "#277da1", weight: "#6a994e" };
      source.addEventListener("point", (message) => {
        const point = JSON.parse(message.data);
        noteDevice(point.deviceEui);
        if (point.eventId && seen.has(point.eventId)) return;
        if (point.eventId) { seen.add(point.eventId); if (seen.size > 512) seen.delete(seen.values().next().value); }
        for (const [name, item] of Object.entries(point.metrics ?? {})) {
          if (!series[name] || typeof item.value !== "number") continue;
          series[name].push({ value: item.value, at: point.receivedAtMs });
          if (series[name].length > 60) series[name].shift();
          draw(name);
        }
        document.querySelector("#device").textContent = point.deviceEui ?? "—";
        document.querySelector("#updated").textContent = new Date(point.receivedAtMs ?? Date.now()).toLocaleTimeString();
      });
      function draw(name) {
        const canvas = document.querySelector('[data-metric="' + name + '"]');
        const ctx = canvas.getContext("2d");
        const values = series[name];
        const width = canvas.width, height = canvas.height, pad = 22;
        ctx.clearRect(0, 0, width, height);
        ctx.strokeStyle = "#d8dee8"; ctx.beginPath(); ctx.moveTo(pad, pad); ctx.lineTo(pad, height-pad); ctx.lineTo(width-pad, height-pad); ctx.stroke();
        if (!values.length) return;
        let min = Math.min(...values.map((p) => p.value)), max = Math.max(...values.map((p) => p.value));
        if (min === max) { min -= 1; max += 1; }
        ctx.strokeStyle = colors[name]; ctx.lineWidth = 2; ctx.beginPath();
        values.forEach((point, index) => {
          const x = pad + index * (width - 2*pad) / Math.max(1, values.length - 1);
          const y = height - pad - (point.value-min) * (height-2*pad) / (max-min);
          if (index === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
        });
        ctx.stroke();
      }
      source.onerror = () => { document.querySelector("#connection").textContent = "reconnecting…"; };
      source.onopen = () => { document.querySelector("#connection").textContent = "live"; };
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
            <section class="grid">
                ${metrics.map(
                    (metric) =>
                        html`<article>
                            <h2>${metric}</h2>
                            <canvas
                                width="360"
                                height="180"
                                data-metric="${metric}"
                                aria-label="${metric} chart"
                            ></canvas>
                        </article>`,
                )}
            </section>
            ${raw(`<script>${script}</script>`)}
        `,
    );
});

export const handler = app.handler();
