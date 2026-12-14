#!/usr/bin/env node
// Debug the function in a file (ADR-0013): find which deployed function it
// is, pick an event, create a debug session on the server, and relay it to a
// fixed local address that an editor attaches to.
//
//   node functions/tools/tagline-debug.mjs <file.js> [event]
//
// The function: the deployed function whose source is the file; otherwise
// the one the file was deployed or debugged as before, the one named like
// the file, or the one you choose (deployed.mjs). When the files differ
// from it, they are deployed first as a new version, recording its
// requests, as "Tagline: deploy current file" does; a compile error stops
// here, with its file:line:column. TAGLINE_DEBUG_DEPLOY=0 debugs the
// deployed version instead, with a warning that breakpoint lines may be
// off.
//
// The events offered, in this order:
//   - the last 3 recorded requests to the function, newest first, those to
//     an earlier version marked with it: they are replayed against the
//     version debugged. Requests are recorded when the function captures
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
// The terminal shows the function's log lines and, when the run ends, its
// result: the HTTP status and body, or the error.
// The relay listens on ws://127.0.0.1:9229/ (TAGLINE_DEBUG_PORT); the
// VS Code entry "Tagline: debug current file" attaches there. It exits when
// the debugger disconnects, and closes the session when it is stopped.
//
// Environment: see deployed.mjs, TAGLINE_DEBUG_PORT (9229) and
// TAGLINE_DEBUG_DEPLOY.
import net from "node:net";
import { existsSync } from "node:fs";
import { basename, dirname, extname, join } from "node:path";
import { pathToFileURL } from "node:url";
import { admin, api, ask, base, deployAgain, fail, findFunction, readSource, tenant } from "./deployed.mjs";

const relayPort = Number(process.env.TAGLINE_DEBUG_PORT || 9229);

// --- which function -------------------------------------------------------------

const [fileArgument, eventArgument] = process.argv.slice(2);
const { file: openFile, hash } = readSource(fileArgument);
// For a file the function imports, the session starts from the function's
// entry; breakpoints apply in each of its files.
const located = await findFunction(openFile, hash);
const { entryFile: file } = located;
let { fn } = located;
const stem = basename(file, extname(file));
if (file !== openFile) console.log(`${basename(openFile)} is part of ${fn.name}, deployed from ${basename(file)}.`);
// Debug the files as they are: deploy them first when they changed.
if (!located.same) {
    if (process.env.TAGLINE_DEBUG_DEPLOY === "0") {
        console.log(`warning: the files differ from ${fn.name}@${fn.version} as deployed; breakpoint lines may be off.`);
    } else {
        console.log(`The files differ from ${tenant}/${fn.name}@${fn.version}; deploying them first.`);
        const deployed = deployAgain(fn, file) ?? fail(`${basename(file)} was not deployed; fix the error above and debug again.`);
        console.log(`Deployed ${basename(file)} as ${tenant}/${fn.name}@${deployed.version}.`);
        fn = deployed;
    }
}

// --- which event ----------------------------------------------------------------

const context = { base, tenant, name: fn.name, admin, fail };
const module = join(dirname(file), `${stem}.debug.mjs`);
const { events = {}, replay = null } = existsSync(module) ? await import(pathToFileURL(module).href) : {};
const choices = [];

// Recorded requests, of this version or an earlier one: a request made
// just before files changed is replayed against the new version.
const capturing = fn.manifest?.debug?.capture_events === true;
const recent = await api("GET", `/api/invocations/${tenant}?function=${encodeURIComponent(fn.name)}&limit=20`);
let found = 0;
for (const record of (recent.json?.invocations ?? []).filter((record) => record.trigger !== "debug")) {
    if (found === 3) break;
    // The recorded event: for the request line, and to leave out the
    // module's own requests and those whose event was not kept.
    const event = (await api("GET", `/api/invocations/${tenant}/${record.id}`)).json?.event;
    if (!event || event.headers?.["user-agent"] === "tagline-debug") continue;
    found += 1;
    const when = new Date(record.startedAtMs).toLocaleTimeString();
    const outcome = record.error ? `${record.status}: ${record.error.message.split("\n")[0]}` : record.status;
    const line = event.method ? `${event.method} ${event.path}` : `${record.trigger} event`;
    const earlier = record.version !== fn.version ? `, made to @${record.version}` : "";
    const signedIn = replay ? ", replayed signed in" : "";
    choices.push({
        name: record.id,
        label: `${line} at ${when} (${outcome}${earlier}${signedIn})`,
        make: async () => (replay ? replay(event, context) : event),
    });
}
if (found === 0) {
    if (capturing) console.log(`No requests to ${fn.name} recorded yet: make one (in a browser, with curl, ...), then debug again.`);
    else console.log(`${fn.name} does not record its requests. To debug real ones, deploy it with "Tagline: deploy current file" (or --capture-events), make a request, then debug again.`);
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
            client.write(reply);
            upstream.pipe(client);
            if (!upgraded) return;
            console.log("debugger attached");
            // Read along what the server sends, for the terminal.
            const frames = new FrameReader(report);
            const head = reply.indexOf("\r\n\r\n");
            if (head >= 0) frames.push(reply.subarray(head + 4));
            upstream.on("data", (chunk) => frames.push(chunk));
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
// --- what the run did, in the terminal -----------------------------------------------

// The messages of a WebSocket byte stream from the server: unmasked frames,
// text messages possibly split over continuation frames.
class FrameReader {
    constructor(onMessage) {
        this.onMessage = onMessage;
        this.buffer = Buffer.alloc(0);
        this.parts = [];
    }

    push(chunk) {
        this.buffer = Buffer.concat([this.buffer, chunk]);
        for (;;) {
            if (this.buffer.length < 2) return;
            const fin = (this.buffer[0] & 0x80) !== 0;
            const opcode = this.buffer[0] & 0x0f;
            const masked = (this.buffer[1] & 0x80) !== 0;
            let length = this.buffer[1] & 0x7f;
            let offset = 2;
            if (length === 126) {
                if (this.buffer.length < 4) return;
                length = this.buffer.readUInt16BE(2);
                offset = 4;
            } else if (length === 127) {
                if (this.buffer.length < 10) return;
                length = Number(this.buffer.readBigUInt64BE(2));
                offset = 10;
            }
            const maskAt = offset;
            if (masked) offset += 4;
            if (this.buffer.length < offset + length) return;
            const payload = Buffer.from(this.buffer.subarray(offset, offset + length));
            if (masked) for (let i = 0; i < payload.length; i += 1) payload[i] ^= this.buffer[maskAt + (i % 4)];
            this.buffer = this.buffer.subarray(offset + length);
            if (opcode === 1 || opcode === 0) {
                this.parts.push(payload);
                if (fin) {
                    const text = Buffer.concat(this.parts).toString("utf8");
                    this.parts = [];
                    try {
                        this.onMessage(JSON.parse(text));
                    } catch {
                        // Not a message for the terminal.
                    }
                }
            }
        }
    }
}

const excerpt = (text, limit = 2000) => (text.length > limit ? `${text.slice(0, limit)}... (${text.length} characters)` : text);

function report(message) {
    if (message.method === "Runtime.consoleAPICalled") {
        const { type, args = [], stackTrace } = message.params;
        const frame = stackTrace?.callFrames?.[0];
        const where = frame ? `  (${basename(decodeURIComponent(new URL(frame.url, "file:///").pathname))}:${frame.lineNumber + 1})` : "";
        const level = { log: "info", warning: "warn" }[type] ?? type;
        console.log(`${level}: ${args.map((arg) => arg.value ?? arg.description ?? "").join(" ")}${where}`);
    } else if (message.method === "Tagline.runFinished") {
        const { status, result, failure, message: text, durationMs } = message.params;
        console.log(`--- the run ${status} in ${durationMs} ms ---`);
        if (status !== "succeeded") {
            console.log(`${failure}: ${excerpt(String(text ?? ""))}`);
        } else if (result && typeof result === "object" && "statusCode" in result) {
            const type = Object.entries(result.headers ?? {}).find(([name]) => name.toLowerCase() === "content-type")?.[1] ?? "";
            console.log(`HTTP ${result.statusCode}${type ? ` ${type}` : ""}`);
            if (result.headers?.location) console.log(`location: ${result.headers.location}`);
            let body = result.body ?? "";
            if (result.isBase64Encoded) body = `(${Buffer.from(body, "base64").length} bytes, base64)`;
            else if (typeof body !== "string") body = JSON.stringify(body);
            if (body) console.log(excerpt(body));
        } else {
            console.log(excerpt(JSON.stringify(result)));
        }
        console.log("Writes went to a copy of the tenant's data and were discarded.");
    }
}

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
