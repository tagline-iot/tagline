// A shared todo list on htmx, with sign-in and two roles. Deploy it with
// deploy.sh todo, which prints the passwords, then open /fn/<tenant>/todos/.
//
//   alice  roles read, write   sees the list, adds, ticks off and removes todos
//   bob    role  read          sees the list; every change answers 403
//
// - tagline:redux keeps the list: a slice's reducer, saved by an entity store
//   in the todo_lists collection, one transaction per change.
// - tagline:underscore filters, sorts and counts the todos for the page.
// - Sign-in checks an Argon2id hash from the todo-users secret and sets a
//   signed session cookie (HS256, todo-session-key). Roles are read from
//   todo-users on every request, so a change there applies at once.
// - Forms and htmx requests carry a CSRF token (todo-csrf).
// - The stylesheet is a tenant static asset (ADR-0011): todo-assets/todo.css,
//   uploaded under todo/.
//
// todo-users holds, as JSON:
//   {"alice": {"hash": "$argon2id$...", "roles": ["read", "write"]}, "bob": {...}}
//
// Routes:
//   GET  /login, POST /login, POST /logout
//   GET  /?filter=all|active|done        the page, or the list alone for htmx
//   POST /todos                          add               (write)
//   POST /todos/:id/toggle               tick or untick    (write)
//   DELETE /todos/:id                    remove            (write)
//   POST /todos/clear-done               remove the done   (write)
//
// The routes are here; the rest is in todo/: state.js (the list), auth.js
// (users and sessions) and views.js (the HTML). tagline-fn deploy includes
// the files todo.js imports (ADR-0006 Bundles).
import { Router, HttpError, requireRole } from "tagline:http";
import { html } from "tagline:html";
import { htmx, render, csrf } from "tagline:htmx";
import { jwt, verifyPassword } from "tagline:crypto";
import { secrets } from "tagline:secrets";
import _ from "tagline:underscore";
import {
    added,
    toggled,
    removed,
    doneCleared,
    lists,
    LIST,
    MAX_TODOS,
    filterOf,
    view,
} from "./todo/state.js";
import {
    COOKIE,
    SESSION_SECONDS,
    DUMMY_HASH,
    users,
    sessionKey,
    cookieOptions,
    session,
    signedIn,
} from "./todo/auth.js";
import { Layout, Login, Todos, Home } from "./todo/views.js";

// --- Routes --------------------------------------------------------------------

const app = new Router();
app.use(htmx(), csrf({ secret: () => secrets.require("todo-csrf") }), session);

app.get("/login", (req, res) => (req.user ? res.redirect(req.url("/")) : Login(req)));

app.post("/login", async (req, res) => {
    const name = String(req.body?.name ?? "").trim();
    const password = String(req.body?.password ?? "");
    const accounts = await users();
    const account = _.has(accounts, name) ? accounts[name] : null;
    const valid = await verifyPassword(password, account?.hash ?? DUMMY_HASH);
    if (!account || !valid) {
        return res.status(422).send(Login(req, { name, error: "Wrong name or password." }));
    }
    const token = await jwt.sign({ sub: name }, await sessionKey(), {
        audience: "todo",
        expiresIn: SESSION_SECONDS,
    });
    res.cookie(COOKIE, token, { ...cookieOptions(req), maxAge: SESSION_SECONDS });
    return res.redirect(303, req.url("/"));
});

app.post("/logout", (req, res) => {
    res.clearCookie(COOKIE, cookieOptions(req));
    return res.redirect(303, req.url("/login"));
});

// Everything below needs a signed-in user who may read.
app.use(signedIn, requireRole("read", "write"));

app.get("/", async (req, res) => {
    const model = view(await lists.get(LIST), filterOf(req));
    return render(req, res, { fragment: () => Todos(req, model), page: () => Home(req, model) });
});

const write = requireRole("write");

/** Applies an action to the list and answers with the re-rendered list. */
async function change(req, action) {
    const { state } = await lists.dispatch(LIST, action);
    return Todos(req, view(state, filterOf(req)));
}

app.post("/todos", write, async (req, res) => {
    const text = String(req.body?.text ?? "").trim();
    const filter = filterOf(req);
    let error = null;
    if (!text || text.length > 200) error = "A todo needs 1-200 characters.";
    else if ((await lists.get(LIST)).items.length >= MAX_TODOS)
        error = `The list holds at most ${MAX_TODOS} todos.`;
    if (error) {
        // 422 keeps htmx's target: the list re-renders with the message.
        return res
            .status(422)
            .send(Todos(req, view(await lists.get(LIST), filter), { text, error }));
    }
    return change(req, added(text, req.user.name));
});

app.post("/todos/clear-done", write, (req) => change(req, doneCleared()));
app.post("/todos/:id/toggle", write, (req) => change(req, toggled(req.params.id)));
app.delete("/todos/:id", write, (req) => change(req, removed(req.params.id)));

// Errors in plain (non-htmx) requests: 403 as a page rather than JSON.
app.use((err, req, res, next) => {
    if (err instanceof HttpError && err.status === 403 && !req.htmx?.request && req.user) {
        return res.status(403).send(
            Layout(
                req,
                "Not allowed",
                html`<main>
                    <p class="error">${err.message}</p>
                    <p><a href="${req.url("/")}">Back to the list</a></p>
                </main>`,
            ),
        );
    }
    return next(err);
});

export const handler = app.handler();
