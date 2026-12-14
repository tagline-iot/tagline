// Helpers for a function's events module (`<name>.debug.mjs`), which offers
// named events to `tagline-debug.mjs`. See that script for the format.

/** name=value pairs from a response's Set-Cookie headers. */
export const cookiesOf = (response) =>
    Object.fromEntries(
        response.headers
            .getSetCookie()
            .map((line) => line.split(";")[0].split("="))
            .map(([name, ...value]) => [name, value.join("=")]),
    );

/** A Cookie header for name=value pairs. */
export const cookieHeader = (cookies) =>
    Object.entries(cookies)
        .map(([name, value]) => `${name}=${value}`)
        .join("; ");

/**
 * The event a function with `"event": "request"` receives for an HTTP call
 * (src/app/functions/http_event.zig). `path` is the part after
 * /fn/<tenant>/<name>, with an optional query string.
 */
export function requestEvent(context, method, path, { cookies = {}, headers = {}, body = null } = {}) {
    const [pathOnly, query = ""] = path.split("?");
    return {
        method,
        path: pathOnly,
        rawPath: `/fn/${context.tenant}/${context.name}${pathOnly}`,
        rawQueryString: query,
        query: Object.fromEntries(new URLSearchParams(query)),
        headers: { host: new URL(context.base).host, "user-agent": "tagline-debug", accept: "*/*", ...headers },
        cookies,
        body,
        isBase64Encoded: false,
        requestContext: { requestId: "tagline-debug", sourceIp: "127.0.0.1", userAgent: "tagline-debug", timeEpochMs: Date.now() },
    };
}
