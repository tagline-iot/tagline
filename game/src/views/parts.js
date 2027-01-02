// Small pieces every page is made of. Numbers that change by the second
// (stores, countdowns) are written with data- attributes, and
// assets/game.js counts them on in the browser; the server sends new values
// only when something happens.
import { html, hx } from "tagline:html";
import { isGood, yields } from "../rules/economy.js";
import { objectOf } from "../rules/objects.js";
import { faceTitle } from "../rules/people.js";
import { covers, RESOURCES } from "../rules/resources.js";

export const number = (value) =>
    String(Math.floor(value ?? 0)).replace(/\B(?=(\d{3})+(?!\d))/g, ",");

export function duration(ms) {
    let left = Math.max(0, Math.ceil(ms / 1000));
    const parts = [];
    for (const [unit, size] of [
        ["d", 86_400],
        ["h", 3600],
        ["m", 60],
        ["s", 1],
    ]) {
        const count = Math.floor(left / size);
        left -= count * size;
        if (count > 0) parts.push(`${count}${unit}`);
    }
    return parts.slice(0, 2).join(" ") || "0s";
}

/** Counts down to `at`. */
export const Countdown = (at, now) =>
    html`<time class="countdown" data-until="${at}">${duration(at - now)}</time>`;

/** A bar that fills from `from` to `to`. */
export const Progress = (from, to, now) => {
    const share = Math.min(100, Math.max(0, ((now - from) / Math.max(1, to - from)) * 100));
    return html`<div class="bar" data-from="${from}" data-to="${to}">
        <i style="width: ${share.toFixed(1)}%"></i>
    </div>`;
};

export const Ago = (at, now) => html`<time class="quiet">${duration(now - at)} ago</time>`;

/** A picture from assets/sprites. */
export const Sprite = (req, name, size = 32, label = "") =>
    html`<img
        class="sprite"
        src="${req.asset(`game/sprites/${name}.png`)}"
        width="${size}"
        height="${size}"
        alt="${label}"
    />`;

/** The picture of a commander or captain; nothing for one without a face. */
export const Face = (req, face, size = 32) =>
    face &&
    html`<span class="face" title="${faceTitle(face)}"
        >${Sprite(req, `face-${face}`, size, faceTitle(face))}</span
    >`;

// What the stores must hold: assets/game.js compares it with them as they fill.
const Needs = (cost) => html`data-needs="${JSON.stringify(cost)}"`;

/** An amount. `short` says whether the stores lack it; leave it out if it is no price to pay. */
export const Resource = (name, amount, short) =>
    html`<span
        class="res ${name} ${short && "short"}"
        ${short !== undefined && Needs({ [name]: amount })}
        ><i></i>${number(amount)}</span
    >`;

/** A price; what `have` does not cover is marked. */
export const Price = (cost, have) =>
    html`<span class="price"
        >${RESOURCES.filter((name) => cost[name] > 0).map((name) =>
            Resource(name, cost[name], have && have[name] < cost[name]),
        )}</span
    >`;

/** How much mines yield on a planet with this `position` and `temperature`; the good ones stand out. */
export const Yields = (planet) =>
    html`<span class="yields"
        >${Object.entries(yields(planet)).map(
            ([name, share]) =>
                html`<span
                    class="res ${name} ${isGood(name, share) && "good"}"
                    title="${name} mines yield ${Math.round(share * 100)} % here"
                    ><i></i>${Math.round(share * 100)}%</span
                > `,
        )}</span
    >`;

export const Units = (units) => {
    const entries = Object.entries(units ?? {});
    if (entries.length === 0) return html`<span class="quiet">none</span>`;
    return html`<span class="units"
        >${entries.map(
            ([id, count]) => html`<span>${number(count)} ${objectOf(id).title}</span> `,
        )}</span
    >`;
};

/**
 * A part of the page that loads itself again when one of `events` arrives on
 * the player's stream. The short delay turns a burst of events into one
 * request; "_gap" comes when the page was disconnected and missed some, and
 * "late" from assets/game.js when a countdown ended and nothing followed.
 *
 * An event of the `world` channel reaches every open page in the same moment.
 * `spreadMs` lets each page wait for a time of its own up to that long, so
 * that they do not all ask at once.
 */
export const Live = (path, events, body, { spreadMs = 0 } = {}) => {
    const delay = 150 + Math.floor(Math.random() * spreadMs);
    return html`<div
        class="live"
        ${hx({
            get: path,
            trigger: [...events.map((name) => `sse:${name}`), "sse:_gap", "late"]
                .map((event) => `${event} delay:${delay}ms`)
                .join(", "),
            // Its own, not what it would inherit from an element around it.
            target: "this",
            pushUrl: false,
            swap: "outerHTML",
        })}
    >
        ${body}
    </div>`;
};

/** How many of something wait for the player. */
export const Badge = (count, what = "unread") =>
    html`<b class="badge" aria-label="${count} ${what}">${count > 99 ? "99+" : count}</b>`;

export const Panel = (title, body, extra) =>
    html`<section class="panel">
        <h2>${title}${extra}</h2>
        ${body}
    </section>`;

/**
 * A button that posts and shows the page it gets back. With `cost` it is
 * disabled for as long as `have` does not cover that, also while the page is open.
 */
export const Action = (path, label, vals = {}, { confirm, disabled, cost, have, kind = "" } = {}) =>
    html`<button
        class="${kind}"
        ${hx({ post: path, vals, target: "#main", swap: "innerHTML", confirm })}
        ${(disabled || (cost && !covers(have, cost))) && html`disabled`}
        ${!disabled && cost && Needs(cost)}
    >
        ${label}
    </button>`;

/** Swaps #main and puts the page's address into the location bar. */
export const PageLink = (path, label, { current = false } = {}) =>
    html`<a
        href="${path}"
        ${hx({ get: path, target: "#main", swap: "innerHTML", pushUrl: true })}
        ${current && html`aria-current="page"`}
        >${label}</a
    >`;
