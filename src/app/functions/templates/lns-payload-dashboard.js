// Tenant dashboard for points published by lns-payload-stream.js.
import { Router } from "tagline:http";
import { html, page, raw } from "tagline:html";
import { streamToken } from "tagline:events";

const app = new Router();
const metrics = ["temperature", "humidity", "weight"];

app.get("/", (req) => {
    const token = streamToken("lns-payload", { ttlSeconds: 3600 });
    const streamUrl = `/stream/${encodeURIComponent(req.context.tenant)}/lns-payload?token=${encodeURIComponent(token)}`;
    const script = `
      const source = new EventSource(${JSON.stringify(streamUrl)});
      const series = Object.fromEntries(${JSON.stringify(metrics)}.map((name) => [name, []]));
      const colors = { temperature: "#e76f51", humidity: "#277da1", weight: "#6a994e" };
      source.addEventListener("point", (message) => {
        const point = JSON.parse(message.data);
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
    return page({
        title: "LNS payload dashboard",
        head: html`<style>
            :root { color-scheme: light; font: 16px system-ui; color: #172033; background: #f5f7fb }
            body { max-width: 960px; margin: 2rem auto; padding: 0 1rem }
            header { display:flex; justify-content:space-between; align-items:baseline }
            .grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(260px,1fr)); gap:1rem }
            article { background:white; border:1px solid #dfe5ee; border-radius:12px; padding:1rem }
            canvas { width:100%; height:180px } small { color:#64748b }
        </style>`,
    }, html`
        <header><h1>LNS payloads</h1><p><span id="connection">connecting…</span> · device <span id="device">—</span> · <span id="updated">—</span></p></header>
        <section class="grid">
            ${metrics.map((metric) => html`<article><h2>${metric}</h2><canvas width="360" height="180" data-metric="${metric}" aria-label="${metric} chart"></canvas></article>`)}
        </section>
        ${raw(`<script>${script}</script>`)}
    `);
});

export const handler = app.handler();
