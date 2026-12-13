// tagline:html: HTML from template literals, escaped by default.
//
//   import { html, page } from "tagline:html";
//
//   const Note = (note) => html`<li class="note">${note.text}</li>`;
//   app.get("/", async (req) => page({ title: "Notes" }, html`
//       <h1>Notes for ${req.auth.sub}</h1>
//       <ul>${notes.map(Note)}</ul>`));
//
// Every value interpolated into `html` is escaped, unless it is itself the
// result of `html`, `raw` or `attrs`. Components are plain functions that
// return `html`; lists are arrays. null, undefined, false and true render
// nothing, as in JSX. Values in URL attributes (href, src, action, ...) must
// be http(s), mailto, tel or relative URLs, otherwise they become "#", so a
// `javascript:` URL from a user cannot run. A value right after `=` is
// quoted for you.
//
// htmx attributes follow the same idea. hx-get, hx-post, hx-put, hx-patch,
// hx-delete, hx-push-url, hx-replace-url, sse-connect and ws-connect are
// URL attributes. hx-on*, hx-vals, hx-vars, hx-headers and hx-trigger can
// run JavaScript, so a value interpolated anywhere inside them must be
// `html`, `raw` or a number, or `html` throws: build them with `hx()`.
//
// The router sends an `html` value as text/html, whether it is returned or
// passed to `res.send`.

const MARK = Symbol.for("tagline.html");

/** Markup that is already safe. Create it with `html`, `raw` or `attrs`. */
export class SafeHtml {
    constructor(value) {
        this.value = value;
    }

    get [MARK]() {
        return true;
    }

    toString() {
        return this.value;
    }

    toJSON() {
        return this.value;
    }
}

export function isSafeHtml(value) {
    return value?.[MARK] === true;
}

const ESCAPES = { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;", "`": "&#96;" };

/** Escape text for HTML content and quoted attribute values. */
export function escape(value) {
    return String(value).replace(/[&<>"'`]/g, (char) => ESCAPES[char]);
}

/** Trust `markup` as HTML as it is. Never pass it anything a user wrote. */
export function raw(markup) {
    return new SafeHtml(String(markup));
}

const URL_ATTRIBUTE = /\s(?:href|src|action|formaction|poster|cite|background|xlink:href|(?:data-)?(?:hx-(?:get|post|put|patch|delete|push-url|replace-url)|sse-connect|ws-connect))\s*=\s*(["']?)$/i;
// htmx attributes whose values htmx may evaluate as JavaScript: hx-on:*,
// `js:` in hx-vals, hx-vars and hx-headers, and `[...]` filters in hx-trigger.
const CODE_ATTRIBUTE_NAME = /^(?:data-)?(?:hx-on(?:[:-].*)?|hx-vals|hx-vars|hx-headers|hx-trigger)$/i;
// hx-push-url and hx-replace-url also take true and false.
const BOOLEAN_URL_ATTRIBUTE = /\s(?:data-)?hx-(?:push|replace)-url\s*=\s*["']?$/i;
// The attribute whose value is open at the end of a tag's text.
const OPEN_ATTRIBUTE = /\s([^\s"'<>\/=]+)\s*=\s*(?:"[^"]*|'[^']*|[^\s"'=<>`]*)$/;
const UNQUOTED_ATTRIBUTE = /=\s*$/;
const SCHEME = /^([a-z][a-z0-9+.-]*):/i;
const SAFE_SCHEMES = new Set(["http", "https", "mailto", "tel"]);

/**
 * `url` if it is http(s), mailto, tel, or relative; otherwise "#". Used for
 * URL attributes in `html`; call it for URLs you put elsewhere.
 */
export function safeUrl(url) {
    const text = String(url).trim();
    // Browsers ignore tabs, newlines and control characters in a scheme:
    // "java\tscript:" is "javascript:".
    const scheme = SCHEME.exec(text.replace(/[\u0000-\u0020\u007f]/g, ""));
    if (!scheme) return text;
    return SAFE_SCHEMES.has(scheme[1].toLowerCase()) ? text : "#";
}

function render(value) {
    if (value === null || value === undefined || value === false || value === true) return "";
    if (isSafeHtml(value)) return value.value;
    if (Array.isArray(value)) return value.map(render).join("");
    if (typeof value === "function") throw new TypeError("html: call the component instead of interpolating the function");
    if (typeof value?.then === "function") throw new TypeError("html: await the value before interpolating it");
    return escape(value);
}

function codeValueError(name) {
    return new TypeError(`html: ${name} can run JavaScript; build it with hx() or pass raw() markup instead of interpolating a value`);
}

function allowedInCode(value) {
    return isSafeHtml(value) || (typeof value === "number" && Number.isFinite(value));
}

/** The attribute a value at the end of `tag` (text since the last `<`) is inside, or null. */
function openAttribute(tag) {
    if (!/^<[a-zA-Z]/.test(tag)) return null;
    // A `>` outside quotes closed the tag: we are in text, not attributes.
    if (tag.replace(/"[^"]*"|'[^']*'/g, "").includes(">")) return null;
    return OPEN_ATTRIBUTE.exec(tag)?.[1] ?? null;
}

/** The `html` template tag: escapes interpolated values. */
export function html(strings, ...values) {
    let out = strings[0];
    // The literal text of the tag being written, with values as "_": values
    // are escaped, so only the template's own text opens tags and quotes.
    let tag = "";
    for (let index = 0; index < values.length; index += 1) {
        let value = values[index];
        const before = strings[index];
        const start = before.lastIndexOf("<");
        tag = start >= 0 ? before.slice(start) : `${tag}_${before}`;
        const attribute = openAttribute(tag);
        if (attribute && CODE_ATTRIBUTE_NAME.test(attribute) && !allowedInCode(value)) throw codeValueError(attribute);
        const url = URL_ATTRIBUTE.exec(before);
        if (url && (value === true || value === false) && BOOLEAN_URL_ATTRIBUTE.test(before)) value = String(value);
        else if (url && !isSafeHtml(value)) value = value === null || value === undefined ? "" : safeUrl(value);
        const unquoted = url ? url[1] === "" : UNQUOTED_ATTRIBUTE.test(before) && !isSafeHtml(value);
        if (unquoted) {
            out += `"${render(value)}"`;
        } else {
            out += render(value);
        }
        out += strings[index + 1];
    }
    return new SafeHtml(out);
}

/**
 * Attributes from an object: `<input ${attrs({ name, value, disabled: !editable })}>`.
 * null, undefined and false leave the attribute out; true writes it bare;
 * arrays are joined with spaces (for `class`); `style` may be an object.
 */
export function attrs(attributes) {
    return renderAttributes(attributes, false);
}

function renderAttributes(attributes, trusted) {
    let out = "";
    for (const [name, value] of Object.entries(attributes ?? {})) {
        if (!/^[a-zA-Z_:][a-zA-Z0-9_.:-]*$/.test(name)) throw new TypeError(`attrs: invalid attribute name ${name}`);
        if (value === null || value === undefined || value === false) continue;
        if (!trusted && CODE_ATTRIBUTE_NAME.test(name) && !allowedInCode(value)) throw codeValueError(name);
        if (value === true) {
            out += ` ${name}`;
            continue;
        }
        let text;
        if (Array.isArray(value)) text = value.filter(Boolean).join(" ");
        else if (name === "style" && typeof value === "object") {
            text = Object.entries(value)
                .filter(([, v]) => v !== null && v !== undefined && v !== false)
                .map(([k, v]) => `${k.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`)}: ${v}`)
                .join("; ");
        } else text = String(value);
        if (URL_ATTRIBUTE.test(` ${name}=`) && !(trusted && (text === "true" || text === "false"))) text = safeUrl(text);
        out += ` ${name}="${escape(text)}"`;
    }
    return new SafeHtml(out);
}

// hx() options and the attributes they become. URL ones go through safeUrl.
const HX_OPTIONS = {
    get: "hx-get", post: "hx-post", put: "hx-put", patch: "hx-patch", delete: "hx-delete",
    target: "hx-target", swap: "hx-swap", select: "hx-select", selectOob: "hx-select-oob",
    pushUrl: "hx-push-url", replaceUrl: "hx-replace-url", confirm: "hx-confirm", prompt: "hx-prompt",
    indicator: "hx-indicator", include: "hx-include", params: "hx-params", sync: "hx-sync",
    encoding: "hx-encoding", disabledElt: "hx-disabled-elt", disinherit: "hx-disinherit",
    inherit: "hx-inherit", preserve: "hx-preserve", validate: "hx-validate", boost: "hx-boost",
    history: "hx-history", historyElt: "hx-history-elt", ext: "hx-ext", trigger: "hx-trigger",
    vals: "hx-vals", headers: "hx-headers", sseConnect: "sse-connect", sseSwap: "sse-swap",
    sseClose: "sse-close", wsConnect: "ws-connect", wsSend: "ws-send",
};

function jsonObject(option, value) {
    if (value === null || typeof value !== "object" || Array.isArray(value)) {
        throw new TypeError(`hx: ${option} must be a plain object`);
    }
    // A JSON object starts with "{", never with "js:" or "javascript:".
    return JSON.stringify(value);
}

/**
 * htmx attributes from an object, safe for any values:
 * `<button ${hx({ post: req.url("/items"), target: "#list", vals: { id } })}>`.
 * `vals` and `headers` are JSON-encoded objects; `trigger` may not hold a
 * `[...]` filter, which htmx evaluates. Write `hx-on:*` handlers yourself.
 */
export function hx(options) {
    const attributes = {};
    for (const [option, value] of Object.entries(options ?? {})) {
        const name = HX_OPTIONS[option];
        if (!name) throw new TypeError(`hx: unknown option ${option}`);
        if (value === null || value === undefined) continue;
        if (option === "vals" || option === "headers") attributes[name] = jsonObject(option, value);
        else if (option === "trigger") {
            const text = String(value);
            if (/[[\]]/.test(text)) throw new TypeError("hx: trigger filters ([...]) run JavaScript; check the condition on the server instead");
            attributes[name] = text;
        } else if (option === "ext") attributes[name] = [].concat(value).join(", ");
        else if (option === "boost" || option === "validate" || option === "preserve" || option === "pushUrl" || option === "replaceUrl" || option === "history") {
            attributes[name] = typeof value === "boolean" ? String(value) : value;
        } else attributes[name] = value;
    }
    return renderAttributes(attributes, true);
}

/** The path the server serves htmx at; a test checks it against the server's. */
export const HTMX_PATH = "/_tagline/htmx/2.0.11";
const HTMX_EXTENSIONS = new Set(["sse", "ws"]);
// Served with htmx; a test checks the name against the server's.
const TAGLINE_WS = "tagline-ws-1.js";

/** The htmx config `page({ htmx })` writes; `htmxConfig` overrides keys. */
export const HTMX_CONFIG = Object.freeze({
    selfRequestsOnly: true,
    // Pages may hold private data: keep htmx from copying them to localStorage.
    historyCacheSize: 0,
    // Swap error responses too, so error fragments render; 204 swaps nothing.
    responseHandling: [
        { code: "204", swap: false },
        { code: "[23]..", swap: true },
        { code: "[45]..", swap: true, error: true },
        { code: "...", swap: false },
    ],
});

function htmxHead(options, config) {
    const extensions = options === true ? [] : [].concat(options.extensions ?? []);
    for (const extension of extensions) {
        if (!HTMX_EXTENSIONS.has(extension)) throw new TypeError(`page: unknown htmx extension ${extension} (use ${[...HTMX_EXTENSIONS].join(", ")})`);
    }
    // ws also loads tagline-ws, which unwraps the stream hub's events.
    const files = ["htmx.min.js", ...extensions.flatMap((extension) => (extension === "ws" ? ["ws.min.js", TAGLINE_WS] : [`${extension}.min.js`]))];
    return html`<meta name="htmx-config" content="${JSON.stringify({ ...HTMX_CONFIG, ...config })}">
${files.map((file) => html`<script src="${HTMX_PATH}/${file}" defer></script>\n`)}`;
}

/**
 * A whole document: doctype, charset, viewport, `title`, then `head`
 * (more `html`), the `styles` and `scripts` URLs, and the body.
 *
 * `htmx: true` or `htmx: { extensions: ["sse", "ws"], errors }` loads htmx
 * from the server with `HTMX_CONFIG` (override keys with `htmxConfig`) and
 * starts the body with `<div id="errors" role="alert">` for error fragments,
 * unless `errors` is false. `csrf: req.csrfToken` (tagline:htmx) sends the
 * token with every htmx request of the page.
 */
export function page(options, body) {
    const { title = "", lang = "en", head, styles = [], scripts = [], bodyAttributes, htmx: htmxOptions, htmxConfig, csrf } = options ?? {};
    // Every htmx request from the page carries the CSRF token.
    const csrfHeader = csrf ? hx({ headers: { "X-CSRF-Token": String(csrf) } }) : "";
    const errors = htmxOptions && htmxOptions.errors !== false ? html`<div id="errors" role="alert"></div>\n` : "";
    return html`<!DOCTYPE html>
<html lang="${lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${title}</title>
${htmxOptions ? htmxHead(htmxOptions, htmxConfig) : ""}${styles.map((href) => html`<link rel="stylesheet" href="${href}">\n`)}${head}
</head>
<body${attrs(bodyAttributes)}${csrfHeader}>
${errors}${body}
${scripts.map((src) => html`<script src="${src}" defer></script>\n`)}</body>
</html>
`;
}
