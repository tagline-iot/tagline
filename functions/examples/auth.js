// A notes API protected by an identity provider's RS256 tokens, with scopes,
// roles and per-document ownership; plus service-to-service tokens signed
// with a shared secret, and an API key. See the "Authentication" section of
// docs/reference/functions-http-router.md.
//
// Configure and deploy (functions/examples/deploy.sh auth does all of it):
//
//   tagline-fn secret set acme jwks-url http://127.0.0.1:8000/.well-known/jwks.json
//   tagline-fn secret set acme jwt-issuer http://127.0.0.1:8000/
//   tagline-fn secret set acme jwt-audience notes-api
//   openssl rand -hex 32 | tagline-fn secret set acme service-key -
//   openssl rand -hex 16 | tee /dev/stderr | tagline-fn secret set acme ops-api-key -
//   tagline-fn deploy acme notes functions/examples/auth.js --request --public \
//       --documents notes=rw --jwks http://127.0.0.1:8000/.well-known/jwks.json \
//       --secret jwks-url --secret jwt-issuer --secret jwt-audience \
//       --secret service-key --secret ops-api-key
//
// Then, with functions/examples/fake-idp.py serve running:
//
//   TOKEN=$(functions/examples/fake-idp.py token --scope "read:notes write:notes")
//   curl -H "authorization: Bearer $TOKEN" http://127.0.0.1:9080/fn/acme/notes/me
import {
    Router,
    HttpError,
    jwtAuth,
    apiKey,
    requireScope,
    requireRole,
    authorize,
    scopesOf,
    rolesOf,
} from "tagline:http";
import { jwt, timingSafeEqual, randomUUID } from "tagline:crypto";
import { secrets } from "tagline:secrets";
import { db } from "tagline:data";

const app = new Router();

// Tokens from the identity provider. Where it is lives in secrets, so the
// same code runs against any provider; the URL must also be granted with
// --jwks. Keys are fetched by the server and cached; a token signed with a
// new key makes it refetch them (at most once a minute).
const user = jwtAuth({
    jwksUri: () => secrets.require("jwks-url"),
    issuer: () => secrets.get("jwt-issuer"),
    audience: () => secrets.get("jwt-audience"),
    algorithms: ["RS256"],
});

// Anyone.
app.get("/", () => ({ service: "notes", docs: "GET /me, GET|POST /notes, GET|DELETE /notes/:id" }));

// Who the token says you are, and what it lets you do.
app.get("/me", user, (req) => ({
    sub: req.auth.sub,
    scopes: [...scopesOf(req)],
    roles: [...rolesOf(req)],
}));

app.get("/notes", user, requireScope("read:notes"), async (req) => {
    const page = await db.query("notes", { where: [["owner", "==", req.auth.sub]], limit: 50 });
    return page.docs.map((doc) => ({ id: doc.id, ...doc.data }));
});

app.post("/notes", user, requireScope("write:notes"), async (req, res) => {
    const text = req.body?.text;
    if (typeof text !== "string" || text.length === 0) throw new HttpError(400, "expected {text}");
    const id = randomUUID();
    await db.create("notes", id, { text, owner: req.auth.sub, at: Date.now() });
    res.status(201).json({ id, text });
});

// Only the owner of a note, or an admin, may read or delete it.
const ownerOrAdmin = authorize(async (req) => {
    const note = await db.get("notes", req.params.id);
    if (!note) throw new HttpError(404, "no such note");
    req.note = note;
    return note.data.owner === req.auth.sub || rolesOf(req).has("admin");
}, "not your note");

app.get("/notes/:id", user, requireScope("read:notes"), ownerOrAdmin, (req) => ({
    id: req.note.id,
    ...req.note.data,
}));

app.delete("/notes/:id", user, requireScope("write:notes"), ownerOrAdmin, async (req, res) => {
    await db.delete("notes", req.params.id);
    res.sendStatus(204);
});

// Everyone's notes: admins only.
app.get(
    "/admin/notes",
    user,
    requireRole("admin"),
    async () => (await db.query("notes", { limit: 100 })).docs.length,
);

// Service-to-service: short-lived HS256 tokens signed with a shared secret.
// POST /service/token with the API key issues one; /service/* accepts it.
const operator = apiKey({
    verify: async (key) =>
        timingSafeEqual(key, await secrets.require("ops-api-key")) && { operator: true },
});

app.post("/service/token", operator, async (req) => {
    const token = await jwt.sign(
        { svc: req.body?.service ?? "batch" },
        await secrets.require("service-key"),
        { expiresIn: 300, audience: "notes-internal" },
    );
    return { token, expiresIn: 300 };
});

const service = jwtAuth({
    secret: () => secrets.require("service-key"),
    algorithms: ["HS256"],
    audience: "notes-internal",
});

app.get("/service/count", service, async (req) => ({
    caller: req.auth.svc,
    notes: (await db.query("notes", { limit: 1000 })).docs.length,
}));

export const handler = app.handler();
