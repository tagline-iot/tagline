// A public HTTP API written with tagline:http, the built-in Express-style router.
// Deploy with --request (the function gets the whole request) and --public
// (no admin credentials; the function checks the caller itself):
//
//   tagline-fn deploy acme api functions/examples/api.js --request --public --kv rw
//
// Then: GET /fn/acme/api?name=Ada, GET /fn/acme/api/echo, POST /fn/acme/api/login,
// GET /fn/acme/api/me, GET /fn/acme/api/notes, GET /fn/acme/api/pixel.gif
import { Router, HttpError, cors, base64Decode } from "tagline:http";
import { kv } from "tagline:data";

const app = new Router();

// Middleware runs for every request; `await next()` runs the rest.
app.use(cors({ origin: "*" }));
app.use(async (req, res, next) => {
    const started = Date.now();
    await next();
    res.set("x-response-time", `${Date.now() - started}ms`);
});

// Returning a value sends it: objects as JSON, strings as HTML.
app.get("/", (req) => ({ hello: req.query.name ?? "anonymous", from: req.ip }));

// Everything the function can see about the request.
app.get("/echo", (req) => req.event);

// Sessions with cookies. invocationId is a random 128-bit id: good enough for a demo.
app.post("/login", async (req, res) => {
    const user = req.body?.user;
    if (!user) throw new HttpError(400, "expected {user}");
    const session = req.context.invocationId;
    await kv.put(`session:${session}`, { user, at: Date.now() });
    res.cookie("session", session, { path: "/fn/", httpOnly: true, sameSite: "lax", maxAge: 3600 })
        .cookie("user", user, { maxAge: 3600 })
        .sendStatus(204);
});

app.post("/logout", (req, res) => res.clearCookie("session", { path: "/fn/" }).sendStatus(204));

// Middleware that guards the routes after it, like Express's requireAuth.
async function requireSession(req, res, next) {
    const session = req.cookies.session && (await kv.get(`session:${req.cookies.session}`));
    if (!session) throw new HttpError(401, "log in first: POST /login");
    req.user = session.user;
    return next();
}

app.get("/me", requireSession, (req) => ({ user: req.user }));

// A sub-router mounted at /notes: per-user notes in KV.
const notes = new Router();
notes.use(requireSession);
notes
    .route("/")
    .get(async (req) => (await kv.get(`notes:${req.user}`)) ?? [])
    .post(async (req, res) => {
        if (typeof req.body?.text !== "string") throw new HttpError(422, "expected {text}");
        const list = (await kv.get(`notes:${req.user}`)) ?? [];
        list.push({ id: list.length + 1, text: req.body.text });
        await kv.put(`notes:${req.user}`, list);
        res.status(201).json(list.at(-1));
    });
notes.delete("/:id", async (req, res) => {
    const list = (await kv.get(`notes:${req.user}`)) ?? [];
    const kept = list.filter((note) => String(note.id) !== req.params.id);
    if (kept.length === list.length) throw new HttpError(404, "no such note");
    await kv.put(`notes:${req.user}`, kept);
    res.sendStatus(204);
});
app.use("/notes", notes);

// Binary responses: send bytes.
const pixel = base64Decode("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7");
app.get("/pixel.gif", (req, res) =>
    res.type("image/gif").set("cache-control", "max-age=60").send(pixel),
);

// Error handlers take four arguments. Without one, HttpError becomes
// {"error": message} with its status, and anything else a 500.
app.use((err, req, res, next) => {
    if (err.status === 401) res.set("www-authenticate", "Cookie");
    return next(err);
});

export const handler = app.handler();
