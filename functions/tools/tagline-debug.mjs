#!/usr/bin/env node
// Debug the function in a file (ADR-0013): find which deployed function it
// is, pick an event, create a debug session on the server, and relay it to a
// fixed local address that an editor attaches to.
//
//   node functions/tools/tagline-debug.mjs <file.js> [event]
//
// The function: the deployed function whose source is the file; otherwise
// the one the file was deployed or debugged as before, the one named like
// the file, or the one you choose (deployed.mjs). When the file differs from
// it, a warning says breakpoint lines may be off.
//
// The events offered, in this order:
//   - the last 3 requests to this version, newest first, when it captures
//     events (deployed with --capture-events). Make the request (in a
//     browser, with curl, ...), then debug it.
//   - from <name>.debug.mjs next to the file, when there is one:
//     `events`, an object of async functions (context) => event, for
//     requests prepared in code. `context` is {base, tenant, name, admin,
//     fail}; functions/tools/debug-events.mjs has helpers.
//   - an empty event, {}.
// Capture removes cookies, tokens, passwords and authorization headers, so
// a recorded request replays signed out. For a function behind a sign-in,
// <name>.debug.mjs exports `replay`, an async function (event, context) =>
// event that signs the request in again; the script sends what it returns.
// Requests the module makes itself (user agent "tagline-debug") are not
// listed.
// Choose with the [event] argument or TAGLINE_DEBUG_EVENT (a name or a
// number); otherwise the script asks. Enter, or no terminal, takes the
// first: the latest request.
//
// The session's script is the file itself, so breakpoints set in it apply.
// The relay listens on ws://127.0.0.1:9229/ (TAGLINE_DEBUG_PORT); the
// VS Code entry "Tagline: debug current file" attaches there. It exits when
// the debugger disconnects, and closes the session when it is stopped.
//
// Environment: see deployed.mjs, and TAGLINE_DEBUG_PORT (9229).
import net from "node:net";
import { existsSync } from "node:fs";
import { basename, dirname, extname, join } from "node:path";
import { pathToFileURL } from "node:url";
import { admin, api, ask, base, fail, findFunction, readSource, tenant } from "./deployed.mjs";

const relayPort = Number(process.env.TAGLINE_DEBUG_PORT || 9229);

// --- which function -------------------------------------------------------------

const [fileArgument, eventArgument] = process.argv.slice(2);
const { file: openFile, hash } = readSource(fileArgument);
// For a file the function imports, the session starts from the function's
// entry; breakpoints apply in each of its files.
const { fn, entryFile: file, same } = await findFunction(openFile, hash);
const stem = basename(file, extname(file));
if (file !== openFile) console.log(`${basename(openFile)} is part of ${fn.name}, deployed from ${basename(file)}.`);
if (!same) console.log(`warning: the files differ from ${fn.name}@${fn.version} as deployed; breakpoint lines may be off. Deploy again ("Tagline: deploy current file") to debug this version.`);

// --- which event ----------------------------------------------------------------

const context = { base, tenant, name: fn.name, admin, fail };
const module = join(dirname(file), `${stem}.debug.mjs`);
const { events = {}, replay = null } = existsSync(module) ? await import(pathToFileURL(module).href) : {};
const choices = [];

const capturing = fn.manifest?.debug?.capture_events === true;
if (capturing) {
    const recent = await api("GET", `/api/invocations/${tenant}?function=${encodeURIComponent(fn.name)}&limit=20`);
    const listed = (recent.json?.invocations ?? []).filter((record) => record.trigger !== "debug" && record.version === fn.version);
    let found = 0;
    for (const record of listed) {
        if (found === 3) break;
        // The recorded event: for the request line, and to leave out the
        // module's own requests and those whose event was not kept.
        const event = (await api("GET", `/api/invocations/${tenant}/${record.id}`)).json?.event;
        if (!event || event.headers?.["user-agent"] === "tagline-debug") continue;
        found += 1;
        const when = new Date(record.startedAtMs).toLocaleTimeString();
        const outcome = record.error ? `${record.status}: ${record.error.message.split("\n")[0]}` : record.status;
        const line = event.method ? `${event.method} ${event.path}` : `${record.trigger} event`;
        const signedIn = replay ? ", replayed signed in" : "";
        choices.push({
            name: record.id,
            label: `${line} at ${when} (${outcome}${signedIn})`,
            make: async () => (replay ? replay(event, context) : event),
        });
    }
    if (found === 0) console.log(`No requests to ${fn.name}@${fn.version} recorded yet: make one (in a browser, with curl, ...), then debug again.`);
} else {
    console.log(`${fn.name} does not record its requests. To debug real ones, deploy it with "Tagline: deploy current file" (or --capture-events), make a request, then debug again.`);
}
for (const [name, make] of Object.entries(events)) choices.push({ name, label: `${name} (${basename(module)})`, make: () => make(context) });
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
    const answer = await ask("Event [1]: ");
    if (answer === "") return choices[0];
    return choices.find((choice) => choice.name === answer) ?? choices[Number(answer) - 1] ?? fail(`no event ${answer}`);
}

const chosen = await choose();
const sourceUrl = pathToFileURL(file).href;
const request = { function: fn.name, version: fn.version, event: await chosen.make(), sourceUrl };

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
