// Debugging todo.js with functions/tools/tagline-debug.mjs (in VS Code: open
// todo.js, choose "Tagline: debug current file", press F5).
//
// The usual way: click in the app, then debug that request; it is listed
// first. Capture removes its cookies and CSRF token, so `replay` signs it in
// again as alice, with a fresh session and token.
//
// Prepared requests, listed after the recorded ones:
//   page         GET /            as alice: the list, rendered
//   add          POST /todos      as alice: adds "Debugged todo" (htmx request)
//   login        POST /login      alice signs in: password check, session cookie
//   signed-out   GET /            without a session: redirected to /login
//
// Needs the example deployed with known passwords:
//   TODO_ALICE_PASSWORD=alice TODO_BOB_PASSWORD=bob functions/examples/deploy.sh todo
// TODO_ALICE_PASSWORD (alice) gives alice's password.
import { cookieHeader, cookiesOf, requestEvent } from "../tools/debug-events.mjs";

const password = process.env.TODO_ALICE_PASSWORD || "alice";
const form = { "content-type": "application/x-www-form-urlencoded" };

/** Sign in as alice: the CSRF cookie and token, and the session cookie. */
async function signIn(context) {
    const app = `${context.base}/fn/${context.tenant}/${context.name}`;
    const agent = { "user-agent": "tagline-debug" };
    const page = await fetch(`${app}/login`, { headers: agent });
    const cookies = cookiesOf(page);
    const token = (await page.text()).match(/name="_csrf" value="([^"]+)"/)?.[1];
    if (!token) context.fail(`GET ${app}/login answered ${page.status} without a CSRF field`);
    const body = new URLSearchParams({ _csrf: token, name: "alice", password }).toString();
    const signed = await fetch(`${app}/login`, {
        method: "POST",
        redirect: "manual",
        headers: { cookie: cookieHeader(cookies), ...form, ...agent },
        body,
    });
    const session = cookiesOf(signed).todo_session;
    if (!session)
        context.fail(
            `alice could not sign in (${signed.status}): deploy with TODO_ALICE_PASSWORD=${password}`,
        );
    return { cookies, token, session, loginBody: body };
}

const html = { accept: "text/html" };

export const events = {
    async page(context) {
        const alice = await signIn(context);
        return requestEvent(context, "GET", "/", {
            cookies: { ...alice.cookies, todo_session: alice.session },
            headers: html,
        });
    },
    async add(context) {
        const alice = await signIn(context);
        return requestEvent(context, "POST", "/todos", {
            cookies: { ...alice.cookies, todo_session: alice.session },
            headers: { ...html, ...form, "hx-request": "true", "x-csrf-token": alice.token },
            body: new URLSearchParams({ text: "Debugged todo" }).toString(),
        });
    },
    async login(context) {
        const alice = await signIn(context);
        return requestEvent(context, "POST", "/login", {
            cookies: alice.cookies,
            headers: { ...html, ...form },
            body: alice.loginBody,
        });
    },
    async "signed-out"(context) {
        return requestEvent(context, "GET", "/", { headers: html });
    },
};

/** A recorded request, with alice's cookies and a CSRF token in place of the removed ones. */
export async function replay(event, context) {
    const alice = await signIn(context);
    // A recorded sign-in signs in by itself: it gets the CSRF cookie only.
    const signingIn = event.method === "POST" && event.path === "/login";
    const cookies = signingIn ? alice.cookies : { ...alice.cookies, todo_session: alice.session };
    const headers = { ...event.headers };
    if ("x-csrf-token" in headers) headers["x-csrf-token"] = alice.token;
    if ("cookie" in headers) headers.cookie = cookieHeader(cookies);
    let body = event.body;
    if (typeof body === "string" && /(^|&)_csrf=/.test(body)) {
        const form = new URLSearchParams(body);
        form.set("_csrf", alice.token);
        body = form.toString();
    }
    return { ...event, headers, body, cookies };
}
