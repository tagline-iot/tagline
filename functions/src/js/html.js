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

const URL_ATTRIBUTE = /\s(?:href|src|action|formaction|poster|cite|background|xlink:href)\s*=\s*(["']?)$/i;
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

/** The `html` template tag: escapes interpolated values. */
export function html(strings, ...values) {
    let out = strings[0];
    for (let index = 0; index < values.length; index += 1) {
        let value = values[index];
        const before = strings[index];
        const url = URL_ATTRIBUTE.exec(before);
        if (url && !isSafeHtml(value)) value = value === null || value === undefined ? "" : safeUrl(value);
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
    let out = "";
    for (const [name, value] of Object.entries(attributes ?? {})) {
        if (!/^[a-zA-Z_:][a-zA-Z0-9_.:-]*$/.test(name)) throw new TypeError(`attrs: invalid attribute name ${name}`);
        if (value === null || value === undefined || value === false) continue;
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
        if (URL_ATTRIBUTE.test(` ${name}=`)) text = safeUrl(text);
        out += ` ${name}="${escape(text)}"`;
    }
    return new SafeHtml(out);
}

/**
 * A whole document: doctype, charset, viewport, `title`, then `head`
 * (more `html`), the `styles` and `scripts` URLs, and the body.
 */
export function page(options, body) {
    const { title = "", lang = "en", head, styles = [], scripts = [], bodyAttributes } = options ?? {};
    return html`<!DOCTYPE html>
<html lang="${lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${title}</title>
${styles.map((href) => html`<link rel="stylesheet" href="${href}">\n`)}${head}
</head>
<body${attrs(bodyAttributes)}>
${body}
${scripts.map((src) => html`<script src="${src}" defer></script>\n`)}</body>
</html>
`;
}
