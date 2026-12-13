// tagline:http: an Express-style router for functions deployed with
// `--request` (an HTTP trigger with "event": "request").
//
//   import { Router, HttpError } from "tagline:http";
//
//   const app = new Router();
//   app.get("/users/:id", async (req, res) => {
//       const user = await db.get("users", req.params.id);
//       if (!user) throw new HttpError(404, "no such user");
//       res.json(user.data);
//   });
//   export const handler = app.handler();
//
// Handlers get (req, res, next). Middleware calls `await next()` to run the
// rest of the chain; error handlers take four arguments (err, req, res, next).
// A handler that returns a value without sending sends that value.
//
// Authentication middleware (jwtAuth, basicAuth, apiKey) sets `req.auth`
// (token claims) or `req.user`; authorization middleware (requireAuth,
// requireScope, requireRole, requireClaim, authorize) answers 401 or 403.

const STATUS_TEXT = {
    200: "OK", 201: "Created", 202: "Accepted", 204: "No Content", 301: "Moved Permanently", 302: "Found",
    303: "See Other", 304: "Not Modified", 307: "Temporary Redirect", 308: "Permanent Redirect", 400: "Bad Request",
    401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 409: "Conflict", 410: "Gone",
    413: "Payload Too Large", 415: "Unsupported Media Type", 422: "Unprocessable Entity", 429: "Too Many Requests",
    500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable",
};

const METHODS = ["get", "post", "put", "patch", "delete", "head", "options"];

/**
 * An error that becomes an HTTP response: `throw new HttpError(404, "no such user")`.
 * `headers` are added to the response, e.g. WWW-Authenticate for a 401.
 */
export class HttpError extends Error {
    constructor(status, message, details, headers) {
        super(message ?? STATUS_TEXT[status] ?? "Error");
        this.name = "HttpError";
        this.status = status;
        this.details = details;
        this.headers = headers;
        // Messages of 4xx errors are for the client; 5xx messages are hidden.
        this.expose = status < 500;
    }
}

// --- base64 ------------------------------------------------------------------

const ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const LOOKUP = new Map([...ALPHABET].map((char, index) => [char, index]));
LOOKUP.set("-", 62).set("_", 63);

export function base64Encode(bytes) {
    let out = "";
    for (let i = 0; i < bytes.length; i += 3) {
        const n = (bytes[i] << 16) | ((bytes[i + 1] ?? 0) << 8) | (bytes[i + 2] ?? 0);
        out += ALPHABET[(n >> 18) & 63] + ALPHABET[(n >> 12) & 63];
        out += i + 1 < bytes.length ? ALPHABET[(n >> 6) & 63] : "=";
        out += i + 2 < bytes.length ? ALPHABET[n & 63] : "=";
    }
    return out;
}

export function base64Decode(text) {
    const clean = text.replace(/[=\s]/g, "");
    const bytes = new Uint8Array(Math.floor((clean.length * 3) / 4));
    let buffer = 0, bits = 0, length = 0;
    for (const char of clean) {
        const value = LOOKUP.get(char);
        if (value === undefined) throw new HttpError(400, "invalid base64 body");
        buffer = (buffer << 6) | value;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            bytes[length++] = (buffer >> bits) & 255;
        }
    }
    return bytes.subarray(0, length);
}

// --- request -------------------------------------------------------------------

function parseForm(text) {
    const out = {};
    for (const pair of text.split("&")) {
        if (!pair) continue;
        const index = pair.indexOf("=");
        const decode = (s) => decodeURIComponent(s.replace(/\+/g, " "));
        const key = decode(index < 0 ? pair : pair.slice(0, index));
        const value = index < 0 ? "" : decode(pair.slice(index + 1));
        out[key] = key in out ? [].concat(out[key], value) : value;
    }
    return out;
}

function mediaType(contentType) {
    return (contentType ?? "").split(";")[0].trim().toLowerCase();
}

/** The incoming request, built from the function's event. */
export class Request {
    constructor(event, context) {
        // A function without --request gets its JSON body as the event:
        // treat that as `POST /` with that body.
        const request = typeof event?.method === "string" && typeof event?.rawPath === "string";
        this.event = event;
        this.context = context;
        this.method = request ? event.method.toUpperCase() : "POST";
        this.path = request ? event.path || "/" : "/";
        this.originalPath = this.path;
        this.baseUrl = "";
        // The mount path of the function: "/fn/acme/todos" for
        // rawPath "/fn/acme/todos/items" and path "/items".
        this.prefix = request ? mountPrefix(event.rawPath, this.path) : "";
        this.params = {};
        this.query = request ? event.query ?? {} : {};
        this.headers = request ? event.headers ?? {} : {};
        this.cookies = request ? event.cookies ?? {} : {};
        this.ip = request ? event.requestContext?.sourceIp ?? null : null;
        this.requestId = request ? event.requestContext?.requestId ?? null : null;
        this.identity = context?.identity ?? null;
        this.locals = {};
        if (!request) {
            this.rawBody = event === undefined ? null : JSON.stringify(event);
            this.body = event;
            return;
        }
        // rawBody: the body as text, or bytes when it is not UTF-8.
        this.rawBody = event.body == null ? null : event.isBase64Encoded ? base64Decode(event.body) : event.body;
        this.body = this.#parseBody();
    }

    /**
     * An absolute path within this function, wherever it is mounted:
     * `req.url("/items")` is "/fn/acme/todos/items" (with `baseUrl` inside
     * a mounted router).
     */
    url(path = "/") {
        const rest = String(path);
        return this.prefix + this.baseUrl + (rest.startsWith("/") ? rest : `/${rest}`);
    }

    /**
     * The URL of one of the tenant's static assets (ADR-0011):
     * `req.asset("css/app.css")` is "/static/acme/css/app.css".
     */
    asset(path) {
        const tenant = this.context?.tenant;
        if (!tenant) throw new Error("req.asset needs the invocation's tenant");
        const rest = String(path).replace(/^\/+/, "");
        return `/static/${encodeURIComponent(tenant)}/${rest.split("/").map(encodeURIComponent).join("/")}`;
    }

    /** A request header, case-insensitively: `req.get("content-type")`. */
    get(name) {
        return this.headers[name.toLowerCase()];
    }

    header(name) {
        return this.get(name);
    }

    /** True if the Content-Type is the given type: `req.is("json")`, `req.is("text/*")`. */
    is(type) {
        const actual = mediaType(this.get("content-type"));
        if (!actual) return false;
        if (type === "json") return actual === "application/json" || actual.endsWith("+json");
        if (type === "form" || type === "urlencoded") return actual === "application/x-www-form-urlencoded";
        if (type.endsWith("/*")) return actual.startsWith(type.slice(0, -1));
        return actual === type.toLowerCase();
    }

    #parseBody() {
        const raw = this.rawBody;
        if (raw == null || raw === "") return undefined;
        if (typeof raw !== "string") return raw;
        if (this.is("json") || (!this.get("content-type") && /^\s*[{[]/.test(raw))) {
            try {
                return JSON.parse(raw);
            } catch {
                throw new HttpError(400, "invalid JSON body");
            }
        }
        if (this.is("form")) return parseForm(raw);
        return raw;
    }
}

// --- response ------------------------------------------------------------------

function serializeCookie(name, value, options = {}) {
    let cookie = `${name}=${encodeURIComponent(String(value))}`;
    if (options.maxAge != null) cookie += `; Max-Age=${Math.floor(options.maxAge)}`;
    if (options.expires) cookie += `; Expires=${new Date(options.expires).toUTCString()}`;
    cookie += `; Path=${options.path ?? "/"}`;
    if (options.domain) cookie += `; Domain=${options.domain}`;
    if (options.httpOnly) cookie += "; HttpOnly";
    if (options.secure) cookie += "; Secure";
    if (options.sameSite) {
        const sameSite = options.sameSite === true ? "Strict" : String(options.sameSite);
        cookie += `; SameSite=${sameSite[0].toUpperCase()}${sameSite.slice(1).toLowerCase()}`;
    }
    return cookie;
}

/** The response under construction; `toResult()` is what the handler returns. */
export class Response {
    constructor(req) {
        this.req = req;
        this.statusCode = 200;
        this.headers = {};
        this.cookies = [];
        this.body = undefined;
        this.isBase64Encoded = false;
        this.sent = false;
        this.locals = req?.locals ?? {};
    }

    status(code) {
        this.statusCode = code;
        return this;
    }

    /** Set a header, or several: `res.set("cache-control", "no-store")`, `res.set({...})`. */
    set(name, value) {
        if (typeof name === "object") {
            for (const [key, item] of Object.entries(name)) this.set(key, item);
            return this;
        }
        if (name.toLowerCase() === "set-cookie") {
            this.cookies.push(...[].concat(value));
            return this;
        }
        this.headers[name.toLowerCase()] = String(value);
        return this;
    }

    header(name, value) {
        return this.set(name, value);
    }

    get(name) {
        return this.headers[name.toLowerCase()];
    }

    /** Set the Content-Type: `res.type("html")`, `res.type("text/csv")`. */
    type(type) {
        const short = { json: "application/json", html: "text/html; charset=utf-8", text: "text/plain; charset=utf-8", xml: "application/xml", bin: "application/octet-stream" };
        return this.set("content-type", short[type] ?? type);
    }

    cookie(name, value, options) {
        this.cookies.push(serializeCookie(name, value, options));
        return this;
    }

    clearCookie(name, options = {}) {
        return this.cookie(name, "", { ...options, maxAge: 0, expires: new Date(0) });
    }

    /** Send JSON. */
    json(value) {
        if (!this.get("content-type")) this.type("json");
        this.body = JSON.stringify(value ?? null);
        return this.end();
    }

    /** Send a string or tagline:html markup (text/html by default), bytes, or an object as JSON. */
    send(body) {
        if (body === undefined || body === null) return this.end();
        if (body instanceof Uint8Array || body instanceof ArrayBuffer) {
            const bytes = body instanceof ArrayBuffer ? new Uint8Array(body) : body;
            if (!this.get("content-type")) this.type("bin");
            this.body = base64Encode(bytes);
            this.isBase64Encoded = true;
            return this.end();
        }
        // tagline:html values are markup, not JSON.
        if (body?.[Symbol.for("tagline.html")] === true) body = body.value;
        else if (typeof body === "object" || typeof body === "number" || typeof body === "boolean") return this.json(body);
        if (!this.get("content-type")) this.type("html");
        this.body = String(body);
        return this.end();
    }

    text(body) {
        if (!this.get("content-type")) this.type("text");
        return this.send(String(body));
    }

    /** Respond with only a status and its reason phrase: `res.sendStatus(204)`. */
    sendStatus(code) {
        this.status(code);
        if (code === 204 || code === 304) return this.end();
        return this.text(STATUS_TEXT[code] ?? String(code));
    }

    redirect(statusOrUrl, maybeUrl) {
        const [code, url] = typeof statusOrUrl === "number" ? [statusOrUrl, maybeUrl] : [302, statusOrUrl];
        return this.status(code).set("location", url).end();
    }

    end(body) {
        if (body !== undefined) this.body = typeof body === "string" ? body : String(body);
        this.sent = true;
        return this;
    }

    /** The function result the platform turns into the HTTP response. */
    toResult() {
        const result = { statusCode: this.statusCode, headers: this.headers };
        if (this.cookies.length) result.cookies = this.cookies;
        if (this.body !== undefined && this.req?.method !== "HEAD") result.body = this.body;
        if (this.isBase64Encoded && result.body !== undefined) result.isBase64Encoded = true;
        return result;
    }
}

// --- routing -------------------------------------------------------------------

// "/users/:id" and "/files/*" (the rest of the path, in params["*"]) to a
// matcher; `prefix` matches the start of a path, at a segment boundary.
function compile(pattern, prefix) {
    if (pattern instanceof RegExp) {
        return (path) => {
            const found = pattern.exec(path);
            if (!found || (!prefix && found[0] !== path)) return null;
            return { params: { ...found.groups }, matched: found[0] };
        };
    }
    const segments = pattern.split("/").filter(Boolean);
    return (path) => {
        const parts = path.split("/").filter(Boolean);
        const params = {};
        for (let i = 0; i < segments.length; i += 1) {
            const segment = segments[i];
            if (segment === "*" || (segment.startsWith(":") && segment.endsWith("*"))) {
                params[segment === "*" ? "*" : segment.slice(1, -1)] = parts.slice(i).map(decodeURIComponent).join("/");
                return { params, matched: path };
            }
            if (i >= parts.length) {
                if (segment.startsWith(":") && segment.endsWith("?")) continue;
                return null;
            }
            if (segment.startsWith(":")) {
                params[segment.slice(1).replace(/\?$/, "")] = decodeURIComponent(parts[i]);
            } else if (segment !== parts[i]) {
                return null;
            }
        }
        if (!prefix && parts.length > segments.length) return null;
        const matched = "/" + parts.slice(0, segments.length).join("/");
        return { params, matched };
    };
}

function mountPrefix(rawPath, path) {
    // "/fn/acme/todos" (no trailing slash) arrives as path "/".
    if (path === "/" && !rawPath.endsWith("/")) return rawPath;
    return rawPath.endsWith(path) ? rawPath.slice(0, rawPath.length - path.length) : "";
}

function isRouter(value) {
    return value instanceof Router;
}

function toHttpError(err) {
    if (err instanceof HttpError) return err;
    const status = Number(err?.status ?? err?.statusCode);
    if (status >= 400 && status < 600) {
        const error = new HttpError(status, err.message, undefined, err.headers);
        error.expose = err.expose ?? status < 500;
        return error;
    }
    return null;
}

/** An Express-style router. Mount routers in routers with `use`. */
export class Router {
    constructor(options = {}) {
        this.stack = [];
        this.options = options;
        for (const method of METHODS) {
            this[method] = (path, ...handlers) => this.#route(method.toUpperCase(), path, handlers);
        }
    }

    /** Middleware or a mounted router: `use(fn)`, `use("/admin", fn, router)`. */
    use(pathOrHandler, ...handlers) {
        const path = typeof pathOrHandler === "string" || pathOrHandler instanceof RegExp ? pathOrHandler : "/";
        if (path !== pathOrHandler) handlers.unshift(pathOrHandler);
        for (const handler of handlers.flat()) {
            if (typeof handler !== "function" && !isRouter(handler)) throw new TypeError("use() takes functions and routers");
            this.stack.push({ method: null, match: compile(path, true), handler, mount: true });
        }
        return this;
    }

    /** A route for every method. */
    all(path, ...handlers) {
        return this.#route(null, path, handlers);
    }

    /** Chain several methods on one path: `app.route("/items").get(list).post(create)`. */
    route(path) {
        const chain = {};
        for (const method of [...METHODS, "all"]) {
            chain[method] = (...handlers) => {
                this[method](path, ...handlers);
                return chain;
            };
        }
        return chain;
    }

    #route(method, path, handlers) {
        const match = compile(path, false);
        for (const handler of handlers.flat()) {
            if (typeof handler !== "function") throw new TypeError(`route handlers must be functions (${method ?? "ALL"} ${path})`);
            this.stack.push({ method, match, handler, mount: false });
        }
        return this;
    }

    /** Run the stack for a request; `done(err)` runs when nothing answered. */
    async dispatch(req, res, done) {
        let index = 0;
        const next = async (err) => {
            if (err === "route" || err === "router") err = undefined;
            while (index < this.stack.length && !res.sent) {
                const layer = this.stack[index++];
                const found = layer.match(req.path);
                if (!found) continue;
                if (layer.method && layer.method !== req.method && !(layer.method === "GET" && req.method === "HEAD")) {
                    req._allowed ??= new Set();
                    req._allowed.add(layer.method);
                    continue;
                }
                const errorHandler = typeof layer.handler === "function" && layer.handler.length === 4;
                if (Boolean(err) !== errorHandler) continue;
                req._allowed = undefined;
                req.params = { ...req.params, ...found.params };
                if (layer.mount) return this.#mount(layer, found, req, res, next, err);
                return this.#call(layer.handler, req, res, next, err);
            }
            if (!res.sent) return done(err);
        };
        return next();
    }

    async #mount(layer, found, req, res, next, err) {
        const { path, baseUrl } = req;
        const rest = path.slice(found.matched.length) || "/";
        const restore = () => {
            req.path = path;
            req.baseUrl = baseUrl;
        };
        if (isRouter(layer.handler)) {
            req.baseUrl = baseUrl + (found.matched === "/" ? "" : found.matched);
            req.path = rest.startsWith("/") ? rest : "/" + rest;
            return layer.handler.dispatch(req, res, (inner) => {
                restore();
                return next(inner);
            });
        }
        return this.#call(layer.handler, req, res, next, err);
    }

    async #call(handler, req, res, next, err) {
        let called = false;
        const step = (value) => {
            called = true;
            return next(value);
        };
        try {
            const result = err ? await handler(err, req, res, step) : await handler(req, res, step);
            if (result !== undefined && !res.sent && !called && !(result instanceof Response)) res.send(result);
        } catch (thrown) {
            if (!called) return next(thrown ?? new Error("thrown undefined"));
            throw thrown;
        }
    }

    /** The function handler: `export const handler = app.handler();` */
    handler() {
        return async (event, context) => {
            let req;
            try {
                req = new Request(event, context);
            } catch (err) {
                return errorResponse(new Response(null), err, this.options);
            }
            const res = new Response(req);
            let failure;
            try {
                await this.dispatch(req, res, (err) => {
                    failure = err;
                });
            } catch (err) {
                failure = err;
            }
            if (failure !== undefined) return errorResponse(res, failure, this.options);
            if (!res.sent) {
                if (req._allowed?.size) {
                    const allowed = [...req._allowed];
                    if (allowed.includes("GET")) allowed.push("HEAD");
                    return errorResponse(res, new HttpError(405, "method not allowed", undefined, { allow: allowed.join(", ") }), this.options);
                }
                return errorResponse(res, new HttpError(404, `cannot ${req.method} ${req.originalPath}`), this.options);
            }
            return res.toResult();
        };
    }
}

function errorResponse(res, err, options) {
    const httpError = toHttpError(err);
    if (!httpError) console.error("unhandled error:", err?.stack ?? String(err));
    const status = httpError?.status ?? 500;
    const message = httpError?.expose ? httpError.message : STATUS_TEXT[status] ?? "error";
    const body = { error: message };
    if (httpError?.details !== undefined && httpError.expose) body.details = httpError.details;
    if (options.exposeErrors && !httpError) body.stack = err?.stack ?? String(err);
    res.sent = false;
    res.headers = { ...res.headers };
    delete res.headers["content-type"];
    if (httpError?.headers) res.set(httpError.headers);
    res.status(status);
    // Middleware may render errors itself (tagline:htmx does, as fragments).
    if (typeof res.renderError === "function") {
        try {
            res.renderError({ status, message, details: httpError?.expose ? httpError.details : undefined, error: err }, res.req, res);
            if (res.sent) return res.toResult();
        } catch (renderFailure) {
            console.error("renderError failed:", renderFailure?.stack ?? String(renderFailure));
            res.sent = false;
        }
    }
    return res.json(body).toResult();
}

/** `new Router()` with Express's name: `const app = createApp();` */
export function createApp(options) {
    return new Router(options);
}

/**
 * CORS middleware: `app.use(cors({ origin: "https://app.example" }))`.
 * Answers preflight OPTIONS requests itself.
 */
export function cors(options = {}) {
    const origins = [].concat(options.origin ?? "*");
    return async (req, res, next) => {
        const origin = req.get("origin");
        const allowed = origins.includes("*") ? (options.credentials ? origin : "*") : origins.includes(origin) ? origin : null;
        if (allowed) {
            res.set("access-control-allow-origin", allowed);
            if (allowed !== "*") res.set("vary", "Origin");
            if (options.credentials) res.set("access-control-allow-credentials", "true");
        }
        if (req.method === "OPTIONS") {
            res.set("access-control-allow-methods", (options.methods ?? ["GET", "POST", "PUT", "PATCH", "DELETE"]).join(", "));
            res.set("access-control-allow-headers", options.headers?.join(", ") ?? req.get("access-control-request-headers") ?? "content-type");
            if (options.maxAge) res.set("access-control-max-age", String(options.maxAge));
            return res.sendStatus(204);
        }
        return next();
    };
}

// --- authentication and authorization --------------------------------------------

function challenge(scheme, params) {
    const parts = Object.entries(params)
        .filter(([, value]) => value !== undefined)
        .map(([key, value]) => `${key}="${String(value).replace(/["\\]/g, "")}"`);
    return parts.length ? `${scheme} ${parts.join(", ")}` : scheme;
}

function unauthorized(message, scheme = "Bearer", params = {}) {
    return new HttpError(401, message, undefined, { "www-authenticate": challenge(scheme, params) });
}

const RESOLVED_OPTIONS = ["secret", "key", "jwksUri", "issuer", "audience", "subject"];

/** The token of an `Authorization: Bearer <token>` header. */
export function bearerToken(req) {
    const header = req.get("authorization") ?? "";
    const match = /^Bearer\s+(\S+)\s*$/i.exec(header);
    return match ? match[1] : undefined;
}

/**
 * Verify a JWT bearer token and put its claims in `req.auth`.
 *
 *   app.use(jwtAuth({
 *       jwksUri: "https://idp.example/.well-known/jwks.json",  // grant it: --jwks <url>
 *       issuer: "https://idp.example/", audience: "my-api", algorithms: ["RS256"],
 *   }));
 *
 * Options are those of `jwt.verify` from tagline:crypto, plus:
 * - `secret`, `key`, `jwksUri`, `issuer`, `audience` and `subject` may be
 *   functions of the request returning the value (or a Promise of it), e.g.
 *   `secret: () => secrets.require("jwt-key")`; null means not given;
 * - `getToken(req)`: where the token is (default: the Bearer header);
 * - `credentialsRequired` (default true): false lets requests without a
 *   token through, unauthenticated; a token that is present must be valid;
 * - `property` (default "auth"): where the claims go on `req`;
 * - `realm`: for the WWW-Authenticate header.
 */
export function jwtAuth(options = {}) {
    const { getToken = bearerToken, credentialsRequired = true, property = "auth", realm, ...verifyOptions } = options;
    return async (req, res, next) => {
        const token = await getToken(req);
        if (!token) {
            if (!credentialsRequired) return next();
            throw unauthorized("a bearer token is required", "Bearer", { realm });
        }
        const { jwt } = await import("tagline:crypto");
        const settings = { ...verifyOptions };
        for (const name of RESOLVED_OPTIONS) {
            if (typeof settings[name] === "function") settings[name] = (await settings[name](req)) ?? undefined;
        }
        try {
            req[property] = await jwt.verify(token, settings);
        } catch (err) {
            if (err?.name !== "JwtError") throw err;
            throw unauthorized(err.message, "Bearer", { realm, error: "invalid_token", error_description: err.message });
        }
        return next();
    };
}

/**
 * HTTP Basic authentication. `verify(user, password, req)` returns the
 * principal to put in `req.user` (true means `{name: user}`), or a falsy
 * value to refuse. Compare passwords with `verifyPassword` from tagline:crypto.
 */
export function basicAuth({ verify, realm = "tagline", property = "user" } = {}) {
    if (typeof verify !== "function") throw new TypeError("basicAuth needs a verify(user, password, req) function");
    return async (req, res, next) => {
        const match = /^Basic\s+(\S+)\s*$/i.exec(req.get("authorization") ?? "");
        if (!match) throw unauthorized("credentials are required", "Basic", { realm, charset: "UTF-8" });
        const { fromBase64, utf8Decode } = await import("tagline:crypto");
        let decoded;
        try {
            decoded = utf8Decode(fromBase64(match[1]));
        } catch {
            throw unauthorized("malformed credentials", "Basic", { realm, charset: "UTF-8" });
        }
        const separator = decoded.indexOf(":");
        if (separator < 0) throw unauthorized("malformed credentials", "Basic", { realm, charset: "UTF-8" });
        const user = decoded.slice(0, separator);
        const principal = await verify(user, decoded.slice(separator + 1), req);
        if (!principal) throw unauthorized("invalid credentials", "Basic", { realm, charset: "UTF-8" });
        req[property] = principal === true ? { name: user } : principal;
        return next();
    };
}

/**
 * API keys from a header (default `x-api-key`) or a query parameter.
 * `verify(key, req)` returns the principal for `req.user`, or a falsy value.
 * Store keys hashed (`digest("sha256", key, "hex")`) and look the hash up.
 */
export function apiKey({ header = "x-api-key", query, verify, property = "user" } = {}) {
    if (typeof verify !== "function") throw new TypeError("apiKey needs a verify(key, req) function");
    return async (req, res, next) => {
        const key = req.get(header) ?? (query ? req.query[query] : undefined);
        if (!key) throw unauthorized("an API key is required", "ApiKey", { header });
        const principal = await verify(key, req);
        if (!principal) throw unauthorized("invalid API key", "ApiKey", { header });
        req[property] = principal === true ? { key } : principal;
        return next();
    };
}

function authenticated(req) {
    return req.auth !== undefined || req.user !== undefined;
}

/** 401 unless an authentication middleware accepted the request. */
export function requireAuth() {
    return (req, res, next) => {
        if (!authenticated(req)) throw unauthorized("authentication is required");
        return next();
    };
}

function words(value) {
    if (value === undefined || value === null) return [];
    if (Array.isArray(value)) return value.flatMap(words);
    return String(value).split(/\s+/).filter(Boolean);
}

/** The scopes of the request: OAuth `scope`/`scp`, Auth0 `permissions`, `req.user.scopes`. */
export function scopesOf(req) {
    const claims = req.auth ?? {};
    return new Set([...words(claims.scope), ...words(claims.scp), ...words(claims.permissions), ...words(req.user?.scopes)]);
}

/** The roles of the request: `roles`, Keycloak `realm_access.roles`, Cognito `cognito:groups`, `groups`, `req.user.roles`. */
export function rolesOf(req) {
    const claims = req.auth ?? {};
    return new Set([
        ...words(claims.roles), ...words(claims.realm_access?.roles), ...words(claims["cognito:groups"]),
        ...words(claims.groups), ...words(req.user?.roles),
    ]);
}

/** 403 unless the request has every one of `scopes`. */
export function requireScope(...scopes) {
    const wanted = scopes.flat();
    return (req, res, next) => {
        if (!authenticated(req)) throw unauthorized("authentication is required");
        const granted = scopesOf(req);
        const missing = wanted.filter((scope) => !granted.has(scope));
        if (missing.length) {
            throw new HttpError(403, `missing scope: ${missing.join(" ")}`, undefined, {
                "www-authenticate": challenge("Bearer", { error: "insufficient_scope", scope: wanted.join(" ") }),
            });
        }
        return next();
    };
}

/** 403 unless the request has at least one of `roles`. */
export function requireRole(...roles) {
    const wanted = roles.flat();
    return (req, res, next) => {
        if (!authenticated(req)) throw unauthorized("authentication is required");
        const granted = rolesOf(req);
        if (!wanted.some((role) => granted.has(role))) throw new HttpError(403, `requires role: ${wanted.join(" or ")}`);
        return next();
    };
}

/**
 * 403 unless claim `name` (a dotted path into `req.auth`, then `req.user`)
 * equals one of `values`, or contains one when it is a list. With no
 * values, the claim only has to be present and truthy.
 */
export function requireClaim(name, ...values) {
    const path = name.split(".");
    const lookup = (object) => path.reduce((value, key) => (value == null ? undefined : value[key]), object);
    return (req, res, next) => {
        if (!authenticated(req)) throw unauthorized("authentication is required");
        const actual = lookup(req.auth) ?? lookup(req.user);
        const ok = values.length === 0 ? Boolean(actual) : asArray(actual).some((value) => values.includes(value));
        if (!ok) throw new HttpError(403, `claim ${name} is not accepted`);
        return next();
    };
}

function asArray(value) {
    return value === undefined ? [] : Array.isArray(value) ? value : [value];
}

/**
 * 403 unless `check(req)` (may be async) returns true: for rules about the
 * resource, e.g. `authorize(async (req) => (await db.get("notes", req.params.id))?.data.owner === req.auth.sub)`.
 */
export function authorize(check, message = "not allowed") {
    return async (req, res, next) => {
        if (!(await check(req))) throw new HttpError(403, message);
        return next();
    };
}
