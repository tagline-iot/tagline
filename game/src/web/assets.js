// The version of the static files. They are cached by browsers, and htmx
// changes pages without loading the style sheet and scripts again, so after a
// deployment a page could show new HTML with old styles.
//
// - Addresses of files end in ?v=<version>, a hash that deploy.sh writes to
//   game_settings/assets when it has uploaded them.
// - The page sends its version with every request (Shell, views/layout.js).
//   When it is not the present one, the next page is loaded as a whole.
import { db } from "tagline:data";
import { SETTINGS } from "../world/store.js";

export async function versioned(req, res, next) {
    const version = (await db.get(SETTINGS, "assets"))?.data.version ?? "0";
    const asset = req.asset.bind(req);
    req.assetVersion = version;
    req.asset = (path) => `${asset(path)}?v=${version}`;
    const theirs = req.get("x-game-version");
    const page = req.method === "GET" && !req.path.includes("/parts/");
    if (page && req.htmx.request && theirs && theirs !== version) {
        const query = Object.entries(req.query).map((pair) =>
            pair.map(encodeURIComponent).join("="),
        );
        res.hx.redirect(`${req.url(req.path)}${query.length > 0 ? `?${query.join("&")}` : ""}`);
        return "";
    }
    return next();
}
