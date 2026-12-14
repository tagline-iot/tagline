#!/usr/bin/env node
// Starts a debug session (ADR-0013) for the todos example on a running
// server, and relays it to a fixed local address so an editor can attach
// without copying the session's one-time URL:
//
//   node functions/examples/todo-debug.mjs [page|add|login|signed-out]
//
//   page         GET /            as alice: the list, rendered (default)
//   add          POST /todos      as alice: adds "Debugged todo" (htmx request)
//   login        POST /login      alice signs in: password check, session cookie
//   signed-out   GET /            without a session: redirected to /login
//
// It signs in as alice over HTTP to get real cookies and a CSRF token, builds
// the request event the function would receive, creates the session, then
// listens on ws://127.0.0.1:9229/ (TAGLINE_DEBUG_PORT) and forwards a
// debugger's connection there to the session. Attach with the VS Code launch
// entry "Tagline: debug todos", or paste the printed devtools:// URL into
// Chrome. It exits when the debugger disconnects.
//
// Only the request of the scenario runs under the debugger: requests from a
// browser are never paused. Breakpoints go in functions/examples/todo.js,
// which the debugger shows as the function's script.
//
// Needs the todos example deployed with known passwords:
//   TODO_ALICE_PASSWORD=alice TODO_BOB_PASSWORD=bob functions/examples/deploy.sh todo
// Environment: TAGLINE_URL (http://127.0.0.1:9080), TAGLINE_ADMIN_USER and
// TAGLINE_ADMIN_PASS (admin/admin), TAGLINE_TENANT (acme),
// TODO_ALICE_PASSWORD (alice), TAGLINE_DEBUG_PORT (9229).
import net from "node:net";
import { realpathSync } from "node:fs";
import { fileURLToPath, pathToFileURL } from "node:url";

const base = (process.env.TAGLINE_URL || "http://127.0.0.1:9080").replace(/\/$/, "");
const admin = "Basic " + Buffer.from(`${process.env.TAGLINE_ADMIN_USER || "admin"}:${process.env.TAGLINE_ADMIN_PASS || "admin"}`).toString("base64");
const tenant = process.env.TAGLINE_TENANT || "acme";
const password = process.env.TODO_ALICE_PASSWORD || "alice";
const relayPort = Number(process.env.TAGLINE_DEBUG_PORT || 9229);
const scenario = process.argv[2] || "page";
const app = `${base}/fn/${tenant}/todos`;
const host = new URL(base).host;
// The debugger shows this file as the function's script, so breakpoints set
// in it in the editor apply to the run.
const sourceUrl = pathToFileURL(realpathSync(fileURLToPath(new URL("todo.js", import.meta.url)))).href;

const fail = (message) => {
    console.error(`error: ${message}`);
    process.exit(1);
};

/** name=value pairs from a response's Set-Cookie headers. */
const cookiesOf = (response) =>
    Object.fromEntries(response.headers.getSetCookie().map((line) => line.split(";")[0].split("=")).map(([name, ...value]) => [name, value.join("=")]));
const cookieHeader = (cookies) => Object.entries(cookies).map(([name, value]) => `${name}=${value}`).join("; ");

/** Sign in as alice: the CSRF cookie and token, and the session cookie. */
async function signIn() {
    const form = await fetch(`${app}/login`).catch((err) => fail(`cannot reach ${base}: ${err.cause?.code || err.message}. Is the server running?`));
    if (form.status === 404) fail(`no todos function in tenant ${tenant}: run the "Tagline: deploy todos" task`);
    const cookies = cookiesOf(form);
    const token = (await form.text()).match(/name="_csrf" value="([^"]+)"/)?.[1];
    if (!token) fail(`GET ${app}/login answered ${form.status} without a CSRF field`);
    const body = new URLSearchParams({ _csrf: token, name: "alice", password }).toString();
    const signed = await fetch(`${app}/login`, {
        method: "POST",
        redirect: "manual",
        headers: { cookie: cookieHeader(cookies), "content-type": "application/x-www-form-urlencoded" },
        body,
    });
    const session = cookiesOf(signed).todo_session;
    if (!session) fail(`alice could not sign in (${signed.status}): deploy with TODO_ALICE_PASSWORD=${password}`);
    return { cookies, token, session, loginBody: body };
}

/** The event the function receives for a request (src/app/functions/http_event.zig). */
function event(method, path, { cookies = {}, headers = {}, body = null } = {}) {
    const [pathOnly, query = ""] = path.split("?");
    return {
        method,
        path: pathOnly,
        rawPath: `/fn/${tenant}/todos${pathOnly}`,
        rawQueryString: query,
        query: Object.fromEntries(new URLSearchParams(query)),
        headers: { host, "user-agent": "todo-debug", accept: "text/html", ...headers },
        cookies,
        body,
        isBase64Encoded: false,
        requestContext: { requestId: "todo-debug", sourceIp: "127.0.0.1", userAgent: "todo-debug", timeEpochMs: Date.now() },
    };
}

async function eventFor(name) {
    const form = { "content-type": "application/x-www-form-urlencoded" };
    if (name === "signed-out") return event("GET", "/");
    const alice = await signIn();
    const cookies = { ...alice.cookies, todo_session: alice.session };
    switch (name) {
        case "page":
            return event("GET", "/", { cookies });
        case "add":
            return event("POST", "/todos", {
                cookies,
                headers: { ...form, "hx-request": "true", "x-csrf-token": alice.token },
                body: new URLSearchParams({ text: "Debugged todo" }).toString(),
            });
        case "login":
            return event("POST", "/login", { cookies: alice.cookies, headers: form, body: alice.loginBody });
        default:
            return fail(`unknown scenario ${name}: use page, add, login or signed-out`);
    }
}

const created = await fetch(`${base}/api/debug/${tenant}`, {
    method: "POST",
    headers: { authorization: admin, "content-type": "application/json" },
    body: JSON.stringify({ function: "todos", event: await eventFor(scenario), sourceUrl }),
});
const session = await created.json();
if (created.status !== 201) fail(`${created.status} ${session.message || JSON.stringify(session)}`);
const target = new URL(session.websocketUrl);
const sessionPath = target.pathname + target.search;

// Relay: rewrite the request line of each connection to the session's path,
// then copy bytes both ways. The token admits one WebSocket; the relay exits
// when that connection closes.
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
    console.log(`Debug session ${session.session} for ${tenant}/todos, scenario ${scenario}, until ${new Date(session.expiresAtMs).toLocaleTimeString()}`);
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
