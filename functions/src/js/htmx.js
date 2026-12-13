// tagline:htmx: htmx-aware requests and responses for tagline:http (ADR-0010).
//
//   import { Router } from "tagline:http";
//   import { html, page, hx } from "tagline:html";
//   import { htmx, render } from "tagline:htmx";
//
//   const app = new Router();
//   app.use(htmx());
//   app.get("/", (req, res) => render(req, res, {
//       page: () => page({ title: "Items", htmx: true }, List(items)),
//       fragment: () => List(items),
//   }));
//
// htmx() adds `req.htmx` (what htmx sent) and `res.hx` (headers htmx acts on),
// turns redirects into HX-Location or HX-Redirect for htmx requests, and
// renders errors of htmx requests as HTML fragments placed in `#errors`.

import { html } from "tagline:html";

/** What htmx sent with a request, read from its HX-* headers. */
export function htmxRequest(req) {
    const header = (name) => req.get?.(name) ?? req.headers?.[name.toLowerCase()];
    const flag = (name) => header(name) === "true";
    return {
        request: flag("HX-Request"),
        boosted: flag("HX-Boosted"),
        historyRestore: flag("HX-History-Restore-Request"),
        target: header("HX-Target") ?? null,
        trigger: header("HX-Trigger") ?? null,
        triggerName: header("HX-Trigger-Name") ?? null,
        currentUrl: header("HX-Current-URL") ?? null,
        prompt: header("HX-Prompt") ?? null,
    };
}

/** True when htmx asked for a fragment: an htmx request, not boosted, not a history restore. */
export function isHtmx(req) {
    const hx = req.htmx ?? htmxRequest(req);
    return hx.request && !hx.boosted && !hx.historyRestore;
}

// Header values must be printable ASCII: no line breaks to split headers.
function headerValue(name, value) {
    const text = String(value);
    if (/[^\x20-\x7e]/.test(text)) throw new TypeError(`htmx: ${name} must be printable ASCII (percent-encode URLs)`);
    return text;
}

// JSON with non-ASCII characters escaped, which JSON.parse reads back.
function json(name, value) {
    const text = JSON.stringify(value).replace(/[^\x20-\x7e]/g, (char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`);
    return headerValue(name, text);
}

const TRIGGER_HEADERS = { receive: "hx-trigger", swap: "hx-trigger-after-swap", settle: "hx-trigger-after-settle" };

/** The `res.hx` helpers: each sets one htmx response header and returns `res.hx`. */
export function htmxResponse(res) {
    const events = { receive: {}, swap: {}, settle: {} };
    const set = (name, value) => {
        res.set(name, headerValue(name, value));
        return hx;
    };
    const hx = {
        /**
         * Trigger client events: `trigger("saved")`, `trigger({ saved: { id } })`,
         * `trigger("saved", { after: "settle" })`. Calls accumulate.
         */
        trigger(nameOrEvents, { after = "receive" } = {}) {
            const header = TRIGGER_HEADERS[after];
            if (!header) throw new TypeError(`htmx: trigger after must be ${Object.keys(TRIGGER_HEADERS).join(", ")}`);
            const target = events[after];
            if (typeof nameOrEvents === "string") target[nameOrEvents] = null;
            else Object.assign(target, nameOrEvents);
            const names = Object.keys(target);
            const plain = names.every((name) => target[name] === null && /^[^\s,{]+$/.test(name));
            res.set(header, plain ? headerValue(header, names.join(", ")) : json(header, target));
            return hx;
        },
        /** Push a URL into the browser history, or `false` to prevent it. */
        pushUrl: (url) => set("hx-push-url", url),
        /** Replace the current URL in the location bar, or `false` to prevent it. */
        replaceUrl: (url) => set("hx-replace-url", url),
        /** Reload the whole page. */
        refresh: () => set("hx-refresh", "true"),
        /** Navigate without a full reload: a path, or `{ path, target, swap, ... }`. */
        location(pathOrSpec) {
            res.set("hx-location", typeof pathOrSpec === "object" ? json("hx-location", pathOrSpec) : headerValue("hx-location", pathOrSpec));
            return hx;
        },
        /** A full page load of `url`. */
        redirect: (url) => set("hx-redirect", url),
        /** Swap the response into a different element (a CSS selector). */
        retarget: (selector) => set("hx-retarget", selector),
        /** Swap with a different strategy: `reswap("outerHTML")`. */
        reswap: (spec) => set("hx-reswap", spec),
        /** Swap only part of the response (a CSS selector). */
        reselect: (selector) => set("hx-reselect", selector),
    };
    return hx;
}

/** Add `HX-Request` to the response's Vary header. */
export function varyOnHtmx(res) {
    const vary = res.get("vary");
    const names = vary ? vary.split(",").map((name) => name.trim().toLowerCase()) : [];
    if (!names.includes("hx-request") && !names.includes("*")) res.set("vary", vary ? `${vary}, HX-Request` : "HX-Request");
}

const ABSOLUTE = /^(?:[a-z][a-z0-9+.-]*:)?\/\/([^/?#]*)/i;

function sameOrigin(url, req) {
    const absolute = ABSOLUTE.exec(url);
    if (!absolute) return true;
    const host = req.get("host");
    return host !== undefined && absolute[1].toLowerCase() === host.toLowerCase();
}

function defaultErrorFragment({ message }) {
    return html`<p class="error">${message}</p>`;
}

/**
 * The middleware: `app.use(htmx({ errorTarget: "#errors", renderError }))`.
 * `renderError({ status, message, details, error }, req)` returns the error
 * fragment; 5xx messages are already generic.
 */
export function htmx({ errorTarget = "#errors", renderError = defaultErrorFragment } = {}) {
    return (req, res, next) => {
        req.htmx = htmxRequest(req);
        res.hx = htmxResponse(res);
        if (req.htmx.request) {
            // htmx follows a 3xx inside its request and would swap the whole
            // target page into the target element: navigate instead.
            res.redirect = (statusOrUrl, maybeUrl) => {
                const url = String(typeof statusOrUrl === "number" ? maybeUrl : statusOrUrl);
                if (sameOrigin(url, req)) res.hx.location(url);
                else res.hx.redirect(url);
                return res.status(200).end();
            };
            res.renderError = (error, request, response) => {
                // A 422 re-renders the form in place, with its messages.
                if (error.status !== 422 && errorTarget) response.hx.retarget(errorTarget).reswap("innerHTML");
                response.send(renderError(error, request));
            };
        }
        return next();
    };
}

/**
 * Answer a full page or a fragment: the fragment for htmx requests (not
 * boosted, not history restores), the page otherwise. Sets Vary: HX-Request.
 * `page` and `fragment` may be values or functions that return them.
 */
export async function render(req, res, { page, fragment }) {
    varyOnHtmx(res);
    const chosen = isHtmx(req) ? fragment : page;
    return res.send(typeof chosen === "function" ? await chosen() : chosen);
}
