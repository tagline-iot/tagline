# tagline:http: the router for HTTP functions

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Router](#router)
- [Handlers and middleware](#handlers-and-middleware)
- [Errors](#errors)
- [req](#req)
- [res](#res)
- [Authentication and authorization](#authentication-and-authorization)
- [Other exports](#other-exports)
- [Without --request](#without---request)
- [Running a handler locally](#running-a-handler-locally)

</details>
<!-- docs-nav:end -->

`tagline:http` is a built-in module for functions that handle HTTP requests.
It is modelled on Express: a `Router` with `get`/`post`/`use`, middleware
that calls `next()`, `req.params`, `res.json()`, `res.cookie()`. It is plain
JavaScript ([functions/src/js/http.js](../../functions/src/js/http.js)),
compiled into the runtime, so a function imports it without bundling
anything.

Deploy the function with `--request`, so that its event is the whole
request. Add `--public` if callers should not need the admin credentials:

```sh
tagline-fn deploy acme api api.js --request --public --kv rw
```

```js
import { Router, HttpError } from "tagline:http";
import { db } from "tagline:data";

const app = new Router();

app.get("/users/:id", async (req, res) => {
    const user = await db.get("users", req.params.id);
    if (!user) throw new HttpError(404, "no such user");
    res.json(user.data);
});

app.post("/users", async (req, res) => {
    const created = await db.create("users", req.body.id, req.body);
    res.status(201).json(created);
});

export const handler = app.handler();
```

`GET /fn/acme/api/users/42` runs the first route with `req.params.id === "42"`.
Paths are relative to the function's URL, `/fn/<tenant>/<name>`. A trailing
slash is kept in `req.path` (`/fn/acme/api/users/` gives `/users/`), and
routes match with or without it.

A complete example, with sessions, a mounted sub-router, CORS and a binary
response, is [functions/examples/api.js](../../functions/examples/api.js).
For HTML pages, return markup built with [tagline:html](functions-html.md),
which escapes values; the router sends it as `text/html`.

## Router

| Method | Does |
|---|---|
| `new Router(options?)`, `createApp(options?)` | A router. `options.exposeErrors: true` adds the stack of unexpected errors to 500 responses; use it only while developing |
| `get`, `post`, `put`, `patch`, `delete`, `head`, `options` `(path, ...handlers)` | A route. `get` also answers `HEAD`, without the body |
| `all(path, ...handlers)` | A route for every method |
| `route(path)` | Chains methods on one path: `app.route("/items").get(list).post(create)` |
| `use([path], ...handlers)` | Middleware, error handlers or a mounted `Router`, for every path that starts with `path` (default `/`) |
| `handler()` | The function's handler: `export const handler = app.handler()` |

**Paths:**
- `:name` matches one segment into `req.params.name` (decoded).
- `:name?` is optional.
- `*` matches the rest of the path into `req.params["*"]`.
- A `RegExp` works too; its named groups become `params`.

**Mounting:** a router mounted with `use("/admin", adminRouter)` sees paths
without the prefix. `req.baseUrl` is `/admin` and `req.path` is the rest.
Middleware functions given to `use` see the full path.

**Order:** handlers run in the order they were added. A matching route for
another method is skipped, and if nothing else answers, the response is 405
with an `Allow` header. If no route matches at all, the response is 404
`{"error": "cannot GET /path"}`.

## Handlers and middleware

A handler is `(req, res, next)`, and may be `async`. It answers by calling a
`res` method that sends, such as `json`, `send`, `sendStatus`, `redirect` or
`end`. If it returns a value without sending, that value is sent: an object
as JSON, a string as HTML.

```js
app.get("/", (req) => ({ hello: req.query.name ?? "anonymous" }));
```

Middleware calls `next()` to run the rest of the chain. With `await next()`,
it can work on the response afterwards:

```js
app.use(async (req, res, next) => {
    const started = Date.now();
    await next();
    res.set("x-response-time", `${Date.now() - started}ms`);
});

async function requireSession(req, res, next) {
    const session = req.cookies.session && (await kv.get(`session:${req.cookies.session}`));
    if (!session) throw new HttpError(401, "log in first");
    req.user = session.user;
    return next();
}
app.get("/me", requireSession, (req) => ({ user: req.user }));
```

## Errors

Throw an error, or pass one to `next(err)`. Handlers with four arguments
`(err, req, res, next)` are error handlers and run only for errors:

```js
app.use((err, req, res, next) => {
    if (err.status === 401) res.set("www-authenticate", "Cookie");
    return next(err); // or answer: res.status(...).json(...)
});
```

An error that no handler answers becomes the response:
- `new HttpError(status, message, details?)` gives that status and
  `{"error": message, "details": ...}`. Any error with a `status` of 400–599
  works the same way.
- For 5xx statuses, the message is replaced by the status text, so internal
  details do not reach the client.
- Any other error gives 500 `{"error": "Internal Server Error"}`, and the
  error and its stack go to the function's log. The log line is kept in the
  invocation record; the `X-Invocation-Id` response header names it (see
  [Function logs, invocation records, traces and replay](functions-observability.md)).
- A JSON body that does not parse gives 400 `{"error": "invalid JSON body"}`.
- No matching route gives 404 `{"error": "cannot GET /path"}`, and a path
  with routes for other methods gives 405 with an `allow` header.

Middleware can render these errors itself by setting `res.renderError =
({ status, message, details, error }, req, res) => res.send(...)`. The
status and the error's headers are already set; `message` is already
generic for 5xx. If it sends nothing or throws, the JSON above is used.
`tagline:htmx` uses this hook to answer htmx requests with HTML fragments.

## req

| Field | Value |
|---|---|
| `method` | `GET`, `POST`, … |
| `path` | The path within the function (or within the mounted router), e.g. `/users/42` |
| `originalPath`, `baseUrl` | The full path within the function, and the mount prefix of the router |
| `prefix` | Where the function is mounted on the server, e.g. `/fn/acme/todos` |
| `url(path)` | An absolute path within the function: `prefix + baseUrl + path`. Use it for links and form actions, which then work wherever the function is mounted |
| `asset(path)` | The URL of one of the tenant's [static assets](tenant-static-assets.md): `req.asset("css/app.css")` is `/static/acme/css/app.css` |
| `params` | Route parameters |
| `query` | Decoded query; repeated keys are joined with `,` |
| `headers`, `get(name)`, `header(name)` | Headers with lowercase names; `get` ignores case |
| `cookies` | Request cookies by name |
| `body` | Parsed body, see below |
| `rawBody` | The body as text, or a `Uint8Array` if it was not UTF-8; `null` when empty |
| `is(type)` | Content-Type test: `is("json")`, `is("form")`, `is("text/*")`, `is("text/csv")` |
| `ip`, `requestId` | The client's address and the request's ID |
| `identity` | The admin user for a function without `--public`; otherwise `null` |
| `context`, `event` | The function's `context` and the raw event |
| `locals` | An object to pass data between middleware, shared with `res.locals` |

**How the body is parsed:**
- `application/json` (or `+json`) is parsed as JSON.
- `application/x-www-form-urlencoded` becomes an object; a repeated key
  becomes an array.
- A body with no Content-Type that starts with `{` or `[` is parsed as JSON.
- A body that is not UTF-8 is a `Uint8Array`.
- Anything else is the text.

Note that `curl -d` sends `application/x-www-form-urlencoded`; add
`-H 'content-type: application/json'` to send JSON.

## res

Methods that set something return `res`, so they chain:
`res.status(201).cookie("a", "1").json(x)`.

| Method | Does |
|---|---|
| `status(code)` | Sets the status (default 200) |
| `set(name, value)`, `set({...})`, `header(name, value)`, `get(name)` | Response headers |
| `type(t)` | Content-Type; `json`, `html`, `text`, `xml`, `bin` or a full type |
| `cookie(name, value, options)` | Adds a `Set-Cookie`. Options: `maxAge` (seconds), `expires`, `path` (default `/`), `domain`, `httpOnly`, `secure`, `sameSite` (`"lax"`, `"strict"`, `"none"` or `true`). The value is URL-encoded |
| `clearCookie(name, options)` | Expires a cookie; give the same `path` it was set with |
| `json(value)` | Sends JSON |
| `send(body)` | Sends a string (HTML unless a type is set), a `Uint8Array` or `ArrayBuffer` (binary, `application/octet-stream` unless set), or an object as JSON |
| `text(body)` | Sends `text/plain` |
| `sendStatus(code)` | Sends the status with its reason phrase as text; 204 and 304 send no body |
| `redirect([code,] url)` | Redirects, 302 by default |
| `end([body])` | Sends what is set so far |
| `locals` | Shared with `req.locals` |

## Authentication and authorization

A function deployed with `--public` decides for itself who may call it. The
router has middleware for the usual schemes. Authentication middleware
checks a credential and puts the caller in `req.auth` (token claims) or
`req.user`, or answers 401 with a `WWW-Authenticate` header.
Authorization middleware then answers 403 unless the caller may do this.

```js
import { Router, jwtAuth, requireScope, requireRole, authorize } from "tagline:http";

const app = new Router();
const user = jwtAuth({
    jwksUri: "https://idp.example/.well-known/jwks.json",   // also granted with --jwks
    issuer: "https://idp.example/",
    audience: "notes-api",
});

app.get("/notes", user, requireScope("read:notes"), listNotes);
app.delete("/notes/:id", user, requireScope("write:notes"), authorize(ownsNote), deleteNote);
app.get("/admin", user, requireRole("admin"), adminPage);
```

`app.use(user)` protects every route that follows it instead.
[functions/examples/auth.js](../../functions/examples/auth.js) is a complete
example. `functions/examples/deploy.sh auth` deploys it, and
[functions/examples/fake-idp.py](../../functions/examples/fake-idp.py)
stands in for the identity provider. The tokens, keys and secrets underneath
are described in [tagline:crypto and tagline:secrets](functions-crypto-and-secrets.md).

### Authentication

| Middleware | Credential | On success |
|---|---|---|
| `jwtAuth(options)` | `Authorization: Bearer <JWT>` | `req.auth` = the claims |
| `basicAuth({verify, realm?})` | `Authorization: Basic ...`; `verify(user, password, req)` returns the user | `req.user` = what `verify` returned (`true` means `{name}`) |
| `apiKey({verify, header?, query?})` | The `x-api-key` header (or `header`), or the query parameter `query`; `verify(key, req)` returns the caller | `req.user` = what `verify` returned (`true` means `{key}`) |

`jwtAuth` takes the options of
[`jwt.verify`](functions-crypto-and-secrets.md#jwtverifytoken-options)
(`secret`, `key` or `jwksUri`, plus `algorithms`, `issuer`, `audience` and
others), and these:

| Option | Default | Does |
|---|---|---|
| `credentialsRequired` | `true` | `false` lets requests without a token through, without `req.auth`; a token that is sent must still be valid |
| `getToken(req)` | the Bearer header | Where the token is, such as a cookie: `(req) => req.cookies.token` |
| `property` | `"auth"` | The `req` property for the claims |
| `realm` | | For `WWW-Authenticate` |

`secret`, `key`, `jwksUri`, `issuer`, `audience` and `subject` may also be
functions of the request, which may be async. The middleware calls them on
every request, so configuration can live in secrets rather than in code:

```js
import { secrets } from "tagline:secrets";

const user = jwtAuth({
    jwksUri: () => secrets.require("jwks-url"),
    issuer: () => secrets.get("jwt-issuer"),        // null: not checked
});
const internal = jwtAuth({ secret: () => secrets.require("service-key"), algorithms: ["HS256"] });
```

An invalid token answers 401 with
`WWW-Authenticate: Bearer error="invalid_token", error_description="..."`,
and the message says why: expired, wrong audience, signature mismatch, and
so on.

### Authorization

| Middleware | Answers 403 unless |
|---|---|
| `requireAuth()` | An authentication middleware accepted the request (otherwise 401) |
| `requireScope(...scopes)` | The caller has every one of `scopes`. A miss also sets `WWW-Authenticate: Bearer error="insufficient_scope"` |
| `requireRole(...roles)` | The caller has at least one of `roles` |
| `requireClaim(name, ...values)` | Claim `name` (a dotted path such as `org.id`, in `req.auth`, then `req.user`) equals one of `values`, or holds one when it is a list. With no values it must be present and truthy |
| `authorize(check, message?)` | `check(req)` returns true; it may be async. Use it for rules about the resource, such as ownership |

Providers put scopes and roles in different claims, and these middleware
read all the common ones. `scopesOf(req)` and `rolesOf(req)` return them as
a `Set`:

| | Read from |
|---|---|
| Scopes | `scope` (space-separated, OAuth 2), `scp` (Entra ID, Okta), `permissions` (Auth0), `req.user.scopes` |
| Roles | `roles`, `realm_access.roles` (Keycloak), `cognito:groups` (Cognito), `groups`, `req.user.roles` |

Authentication and authorization failures go through the router's error
handling, so an error handler (`app.use((err, req, res, next) => ...)`)
sees them as `HttpError`s with status 401 or 403.

## Other exports

| Export | Does |
|---|---|
| `HttpError` | `new HttpError(status, message?, details?, headers?)`; `headers` are added to the error response |
| `cors(options)` | Middleware that sets `Access-Control-Allow-Origin` for `origin` (a string or a list; `*` by default), with `credentials: true` for cookies. The server answers preflight `OPTIONS` requests itself, for any origin, before they reach the function |
| `base64Encode(bytes)`, `base64Decode(text)` | Between `Uint8Array` and base64 |
| `bearerToken(req)` | The token of an `Authorization: Bearer` header, or `undefined` |
| `Request`, `Response` | The classes behind `req` and `res`, to test handlers without a server |

## Without --request

A function without `--request` gets only its JSON body as the event, and
only through `POST /fn/<tenant>/<name>`. The router treats that as `POST /`
with the event as `req.body`, so `app.post("/", ...)` handles it. The same
applies to events from other triggers, such as documents or schedules.

## Running a handler locally

`tagline-fn run` runs a function without a server. Pass a request event; the
fields the router needs are `method`, `path` and `rawPath`, and the others
default to empty. `--data` gives it a local SQLite file for `tagline:data`:

```sh
tagline-fn run functions/examples/api.js \
  '{"method":"GET","path":"/","rawPath":"/fn/local/api","query":{"name":"Ada"}}' --data /tmp/local.db
# {"statusCode":200,"headers":{...,"content-type":"application/json"},"body":"{\"hello\":\"Ada\",\"from\":null}"}
```

Add `--trace` to print each storage call. To run a request the server
received again, deploy with `--capture-events` and use `tagline-fn replay`
([Replay](functions-observability.md#replay)).
