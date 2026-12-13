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
import { Router, HttpError, requireRole } from "tagline:http";
import { html, page, hx } from "tagline:html";
import { htmx, render, csrf, csrfField } from "tagline:htmx";
import { createSlice, createEntityStore } from "tagline:redux";
import { jwt, verifyPassword, randomUUID } from "tagline:crypto";
import { secrets } from "tagline:secrets";
import _ from "tagline:underscore";

// --- State -----------------------------------------------------------------

const todos = createSlice({
    name: "todos",
    initialState: { items: [] },
    reducers: {
        added: {
            reducer(state, { payload }) {
                state.items.push(payload);
            },
            prepare: (text, by) => ({ payload: { id: randomUUID(), text, done: false, by, createdAt: Date.now() } }),
        },
        toggled(state, { payload: id }) {
            const item = state.items.find((todo) => todo.id === id);
            if (item) item.done = !item.done;
        },
        removed(state, { payload: id }) {
            state.items = state.items.filter((todo) => todo.id !== id);
        },
        doneCleared(state) {
            state.items = state.items.filter((todo) => !todo.done);
        },
    },
});

const { added, toggled, removed, doneCleared } = todos.actions;
const lists = createEntityStore({ reducer: todos.reducer, collection: "todo_lists" });
const LIST = "shared";
const MAX_TODOS = 500;

const FILTERS = { all: () => true, active: (todo) => !todo.done, done: (todo) => todo.done };

/** The filter a request asks for; anything unknown is "all". */
const filterOf = (req) => {
    const filter = req.body?.filter ?? req.query.filter;
    return _.has(FILTERS, filter) ? filter : "all";
};

/** What the page shows: the todos that pass the filter, oldest first, and the counts. */
function view(state, filter) {
    return {
        filter,
        todos: _.chain(state.items).filter(FILTERS[filter]).sortBy("createdAt").value(),
        counts: _.defaults(_.countBy(state.items, (todo) => (todo.done ? "done" : "active")), { active: 0, done: 0 }),
    };
}

// --- Users and sessions ------------------------------------------------------

const COOKIE = "todo_session";
const SESSION_SECONDS = 8 * 3600;
// Verified against when the user does not exist, so a wrong name takes as
// long as a wrong password.
const DUMMY_HASH = "$argon2id$v=19$m=19456,t=2,p=1$8PiSdh59unjePgM3ECQRaA+oHCxv1n1kHVusoIr6Ah4$lqxSNZxINnHfognuiMVljYt7b51TxkY8Q1uIYTq58Gc";

async function users() {
    const parsed = JSON.parse(await secrets.require("todo-users"));
    if (!_.isObject(parsed) || _.isArray(parsed)) throw new Error("todo-users must be a JSON object");
    return parsed;
}

const sessionKey = () => secrets.require("todo-session-key");
const secure = (req) => req.get("x-forwarded-proto") === "https";
const cookieOptions = (req) => ({ path: req.prefix || "/", httpOnly: true, sameSite: "lax", secure: secure(req) });

/** Sets req.user = {name, roles} from a valid session cookie; otherwise leaves it unset. */
async function session(req, res, next) {
    const token = req.cookies[COOKIE];
    if (token) {
        const secret = await sessionKey();
        let claims = null;
        try {
            claims = await jwt.verify(token, { secret, algorithms: ["HS256"], audience: "todo" });
        } catch {
            // Expired or tampered with: signed out.
        }
        const account = claims && (await users())[claims.sub];
        if (account) req.user = { name: claims.sub, roles: [].concat(account.roles ?? []) };
    }
    return next();
}

/** Sends signed-out visitors to the sign-in page; htmx requests load it as a whole page. */
function signedIn(req, res, next) {
    if (req.user) return next();
    const login = req.url("/login");
    if (req.htmx.request) {
        res.hx.redirect(login);
        return "";
    }
    return res.redirect(login);
}

const canWrite = (req) => req.user.roles.includes("write");

// --- Views ---------------------------------------------------------------------

const Layout = (req, title, body) => page({
    title,
    htmx: true,
    csrf: req.csrfToken,
    styles: [req.asset("todo/todo.css")],
}, body);

const Login = (req, { name = "", error } = {}) => Layout(req, "Sign in · Todos", html`
    <main class="login">
        <h1>Todos</h1>
        <form method="post" action="${req.url("/login")}">
            ${csrfField(req)}
            <label>Name <input name="name" value="${name}" autocomplete="username" required autofocus></label>
            <label>Password <input name="password" type="password" autocomplete="current-password" required></label>
            ${error && html`<p class="error">${error}</p>`}
            <button>Sign in</button>
        </form>
    </main>`);

const Todo = (req, todo, filter) => {
    const writable = canWrite(req);
    return html`<li class="${todo.done ? "done" : ""}">
        <input type="checkbox" aria-label="Done" ${todo.done ? html`checked` : ""} ${writable
            ? hx({ post: req.url(`/todos/${todo.id}/toggle`), vals: { filter }, target: "#todos", swap: "outerHTML" })
            : html`disabled`}>
        <span class="text">${todo.text}</span>
        <small>${todo.by}</small>
        ${writable && html`<button class="remove" aria-label="Remove" ${hx({
            delete: req.url(`/todos/${todo.id}`), vals: { filter }, target: "#todos", swap: "outerHTML", confirm: "Remove this todo?",
        })}>×</button>`}
    </li>`;
};

const FilterLink = (req, name, label, current) => html`<a href="${req.url(`/?filter=${name}`)}"
    class="${name === current ? "current" : ""}"
    ${hx({ get: req.url(`/?filter=${name}`), target: "#todos", swap: "outerHTML", pushUrl: true })}>${label}</a>`;

/** The list with its form and footer: every change answers with this, swapped whole. */
const Todos = (req, { filter, todos: visible, counts }, { text = "", error } = {}) => html`<section id="todos">
    ${canWrite(req) && html`<form class="add" ${hx({ post: req.url("/todos"), vals: { filter }, target: "#todos", swap: "outerHTML" })}>
        <input name="text" value="${text}" placeholder="What needs doing?" maxlength="200" aria-label="New todo" autofocus>
        <button>Add</button>
        ${error && html`<p class="error">${error}</p>`}
    </form>`}
    ${visible.length
        ? html`<ul class="todos">${visible.map((todo) => Todo(req, todo, filter))}</ul>`
        : html`<p class="empty">${filter === "all" ? "Nothing to do." : `No ${filter} todos.`}</p>`}
    <footer>
        <span>${counts.active} left · ${counts.done} done</span>
        <nav>${FilterLink(req, "all", "All", filter)} ${FilterLink(req, "active", "Active", filter)} ${FilterLink(req, "done", "Done", filter)}</nav>
        ${canWrite(req) && counts.done > 0 && html`<button ${hx({
            post: req.url("/todos/clear-done"), vals: { filter }, target: "#todos", swap: "outerHTML", confirm: "Remove every done todo?",
        })}>Clear done</button>`}
    </footer>
</section>`;

const Home = (req, model) => Layout(req, "Todos", html`
    <header>
        <h1>Todos</h1>
        <span>${req.user.name} <small>(${req.user.roles.join(", ")})</small></span>
        <form method="post" action="${req.url("/logout")}">${csrfField(req)}<button>Sign out</button></form>
    </header>
    ${!canWrite(req) && html`<p class="notice">You can read this list but not change it.</p>`}
    <main>${Todos(req, model)}</main>`);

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
    const token = await jwt.sign({ sub: name }, await sessionKey(), { audience: "todo", expiresIn: SESSION_SECONDS });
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
    else if ((await lists.get(LIST)).items.length >= MAX_TODOS) error = `The list holds at most ${MAX_TODOS} todos.`;
    if (error) {
        // 422 keeps htmx's target: the list re-renders with the message.
        return res.status(422).send(Todos(req, view(await lists.get(LIST), filter), { text, error }));
    }
    return change(req, added(text, req.user.name));
});

app.post("/todos/clear-done", write, (req) => change(req, doneCleared()));
app.post("/todos/:id/toggle", write, (req) => change(req, toggled(req.params.id)));
app.delete("/todos/:id", write, (req) => change(req, removed(req.params.id)));

// Errors in plain (non-htmx) requests: 403 as a page rather than JSON.
app.use((err, req, res, next) => {
    if (err instanceof HttpError && err.status === 403 && !req.htmx?.request && req.user) {
        return res.status(403).send(Layout(req, "Not allowed", html`<main><p class="error">${err.message}</p>
            <p><a href="${req.url("/")}">Back to the list</a></p></main>`));
    }
    return next(err);
});

export const handler = app.handler();
