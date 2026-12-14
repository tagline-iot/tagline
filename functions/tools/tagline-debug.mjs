#!/usr/bin/env node
// Debug the function in a file (ADR-0013): find which deployed function it
// is, pick an event, create a debug session on the server, and relay it to a
// fixed local address that an editor attaches to.
//
//   node functions/tools/tagline-debug.mjs <file.js> [event]
//
// The function: the deployed function whose source has the file's SHA-256.
// Without one, the function named like the file, with a warning that
// breakpoint lines may be off.
//
// The events offered, in this order:
//   - <name>.debug.mjs next to the file: a module exporting `events`, an
//     object of async functions (context) => event, for events that need
//     work first, such as signing in. `context` is {base, tenant, name,
//     admin, fail}; functions/tools/debug-events.mjs has helpers.
//   - <name>.events.json next to the file: {"<event name>": <event>, ...}.
//   - the last 3 invocations of this version, when it captures events
//     (deployed with --capture-events). Capture removes cookies, tokens and
//     authorization headers, so a replay is signed out. When the events
//     module also exports `replay`, an async function (event, context) =>
//     event, the script fetches the recorded event and sends what `replay`
//     makes of it instead, e.g. with a fresh sign-in. Requests the module
//     makes itself (user agent "tagline-debug") are not listed.
//   - an empty event, {}.
// Choose with the [event] argument or TAGLINE_DEBUG_EVENT (a name or a
// number); otherwise the script asks, or takes the first without a terminal.
//
// The session's script is the file itself, so breakpoints set in it apply.
// The relay listens on ws://127.0.0.1:9229/ (TAGLINE_DEBUG_PORT); the
// VS Code entry "Tagline: debug current file" attaches there. It exits when
// the debugger disconnects, and closes the session when it is stopped.
//
// Environment: TAGLINE_URL (http://127.0.0.1:9080), TAGLINE_ADMIN_USER and
// TAGLINE_ADMIN_PASS (admin/admin), TAGLINE_TENANT (acme).
import net from "node:net";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, realpathSync } from "node:fs";
import { basename, dirname, extname, join } from "node:path";
import { createInterface } from "node:readline/promises";
import { pathToFileURL } from "node:url";

const base = (process.env.TAGLINE_URL || "http://127.0.0.1:9080").replace(/\/$/, "");
const admin = "Basic " + Buffer.from(`${process.env.TAGLINE_ADMIN_USER || "admin"}:${process.env.TAGLINE_ADMIN_PASS || "admin"}`).toString("base64");
const tenant = process.env.TAGLINE_TENANT || "acme";
const relayPort = Number(process.env.TAGLINE_DEBUG_PORT || 9229);

const fail = (message) => {
    console.error(`error: ${message}`);
    process.exit(1);
};

async function api(method, path, body) {
    const response = await fetch(`${base}${path}`, {
        method,
        headers: { authorization: admin, "content-type": "application/json" },
        body: body === undefined ? undefined : JSON.stringify(body),
    }).catch((err) => fail(`cannot reach ${base}: ${err.cause?.code || err.message}. Is the server running?`));
    const text = await response.text();
    let json = null;
    try {
        json = JSON.parse(text);
    } catch {}
    return { status: response.status, json, text };
}

// --- which function -------------------------------------------------------------

const [fileArgument, eventArgument] = process.argv.slice(2);
if (!fileArgument) fail("usage: tagline-debug.mjs <file.js> [event]");
if (!existsSync(fileArgument)) fail(`no such file: ${fileArgument}`);
const file = realpathSync(fileArgument);
const stem = basename(file, extname(file));
const hash = createHash("sha256").update(readFileSync(file)).digest("hex");

const listed = await api("GET", `/api/functions/${tenant}`);
if (listed.status !== 200) fail(`listing ${tenant}'s functions: ${listed.status} ${listed.text}`);
const deployed = listed.json.functions;
let fn = deployed.find((item) => item.sha256 === hash);
if (!fn) {
    fn = deployed.find((item) => item.name === stem);
    if (!fn) {
        fail(`${basename(file)} is not deployed in tenant ${tenant}: no function has its content or its name (deployed: ${deployed.map((item) => item.name).join(", ") || "none"})`);
    }
    console.log(`warning: ${basename(file)} differs from ${fn.name}@${fn.version} as deployed; breakpoint lines may be off. Deploy it again to debug this version.`);
}

// --- which event ----------------------------------------------------------------

const context = { base, tenant, name: fn.name, admin, fail, replay: null };
const choices = [];
const module = join(dirname(file), `${stem}.debug.mjs`);
if (existsSync(module)) {
    const imported = await import(pathToFileURL(module).href);
    const { events = {} } = imported;
    context.replay = imported.replay;
    for (const [name, make] of Object.entries(events)) choices.push({ name, label: `${name} (${basename(module)})`, make: () => make(context) });
}
const json = join(dirname(file), `${stem}.events.json`);
if (existsSync(json)) {
    let events;
    try {
        events = JSON.parse(readFileSync(json, "utf8"));
    } catch (err) {
        fail(`${basename(json)}: ${err.message}`);
    }
    for (const [name, event] of Object.entries(events)) choices.push({ name, label: `${name} (${basename(json)})`, make: async () => event });
}
if (fn.manifest?.debug?.capture_events) {
    const recent = await api("GET", `/api/invocations/${tenant}?function=${encodeURIComponent(fn.name)}&limit=10`);
    const listed = (recent.json?.invocations ?? []).filter((record) => record.trigger !== "debug" && record.version === fn.version);
    // The recorded events, for the request line and to leave out our own.
    const records = [];
    for (const record of listed) {
        if (records.length === 3) break;
        const full = await api("GET", `/api/invocations/${tenant}/${record.id}`);
        const event = full.json?.event;
        if (event?.headers?.["user-agent"] === "tagline-debug") continue;
        records.push({ ...record, event });
    }
    for (const record of records) {
        const when = new Date(record.startedAtMs).toLocaleTimeString();
        const outcome = record.error ? `${record.status}: ${record.error.message.split("\n")[0]}` : record.status;
        const line = record.event?.method ? `${record.event.method} ${record.event.path} ` : record.event ? "" : "(event not recorded) ";
        const replayed = context.replay && record.event ? ", replayed signed in" : "";
        choices.push({ name: record.id, label: `${line}at ${when} (invocation ${record.id.slice(0, 8)}, ${record.trigger}, ${outcome}${replayed})`, invocation: record.id, event: record.event });
    }
}
choices.push({ name: "empty", label: "empty event {}", make: async () => ({}) });

async function choose() {
    const wanted = eventArgument || process.env.TAGLINE_DEBUG_EVENT;
    if (wanted) {
        const found = choices.find((choice) => choice.name === wanted) ?? choices[Number(wanted) - 1];
        return found ?? fail(`no event ${wanted}; choose from: ${choices.map((choice) => choice.name).join(", ")}`);
    }
    if (choices.length === 1 || !process.stdin.isTTY) return choices[0];
    console.log(`Debug ${tenant}/${fn.name}@${fn.version} with which event?`);
    choices.forEach((choice, index) => console.log(`  ${index + 1}) ${choice.label}`));
    const prompt = createInterface({ input: process.stdin, output: process.stdout });
    const answer = (await prompt.question(`Event [1]: `)).trim();
    prompt.close();
    if (answer === "") return choices[0];
    return choices.find((choice) => choice.name === answer) ?? choices[Number(answer) - 1] ?? fail(`no event ${answer}`);
}

const chosen = await choose();
const sourceUrl = pathToFileURL(file).href;
const request = chosen.invocation && context.replay && chosen.event
    ? { function: fn.name, version: fn.version, event: await context.replay(chosen.event, context), sourceUrl }
    : chosen.invocation
    ? { invocationId: chosen.invocation, sourceUrl }
    : { function: fn.name, version: fn.version, event: await chosen.make(), sourceUrl };

// --- the session and the relay ------------------------------------------------------

const created = await api("POST", `/api/debug/${tenant}`, request);
if (created.status !== 201) fail(`${created.status} ${created.json?.message ?? created.text}`);
const session = created.json;
const target = new URL(session.websocketUrl);
const sessionPath = target.pathname + target.search;

// Rewrite each connection's request line to the session's path, then copy
// bytes both ways. The token admits one WebSocket; exit when it closes.
const relay = net.createServer((client) => {
    client.once("data", (first) => {
        const text = first.toString("latin1");
        const end = text.indexOf("\r\n");
        const [method, , version] = text.slice(0, end).split(" ");
        const upstream = net.connect(Number(target.port || 80), target.hostname, () => {
            upstream.write(Buffer.concat([Buffer.from(`${method} ${sessionPath} ${version}`, "latin1"), first.subarray(end)]));
            client.pipe(upstream);
        });
        let upgraded = false;
        upstream.once("data", (reply) => {
            upgraded = reply.toString("latin1").startsWith("HTTP/1.1 101");
            if (upgraded) console.log("debugger attached");
            client.write(reply);
            upstream.pipe(client);
        });
        const close = () => {
            client.destroy();
            upstream.destroy();
            if (upgraded) {
                console.log("debugger detached; the debug session has ended");
                process.exit(0);
            }
        };
        client.on("close", close).on("error", close);
        upstream.on("close", close).on("error", close);
    });
});
relay.on("error", (err) => fail(`cannot listen on 127.0.0.1:${relayPort}: ${err.code}`));
relay.listen(relayPort, "127.0.0.1", () => {
    console.log(`Debug session ${session.session} for ${tenant}/${fn.name}@${fn.version}, event ${chosen.label}, until ${new Date(session.expiresAtMs).toLocaleTimeString()}`);
    console.log(`Chrome: devtools://devtools/bundled/js_app.html?v8only=true&ws=127.0.0.1:${relayPort}/`);
    console.log(`Debug session ready: attach to ws://127.0.0.1:${relayPort}/`);
});
// Stopped (the editor's debugging stopped, or Ctrl-C): close the session on
// the server too, or the tenant cannot start another until it times out.
const stop = async () => {
    await fetch(`${base}/api/debug/${tenant}/${session.session}`, { method: "DELETE", headers: { authorization: admin } }).catch(() => {});
    console.log("stopped; the debug session is closed");
    process.exit(0);
};
process.on("SIGTERM", stop).on("SIGINT", stop).on("SIGHUP", stop);
// The server ends a session nobody attaches to after 10 minutes.
setTimeout(() => fail("no debugger attached within 10 minutes"), 10 * 60 * 1000).unref();
