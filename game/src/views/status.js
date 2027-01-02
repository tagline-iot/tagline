// Whether a commander is online: a mark that changes by itself.
import { streamToken } from "tagline:events";
import { html, hx } from "tagline:html";
import { relationOf } from "../rules/friends.js";
import { WORLD_CHANNEL } from "../world/live.js";
import { statusEvent } from "../world/presence.js";

export const StatusMark = (online) => {
    const label = online ? "online" : "offline";
    return html`<i class="${label}" role="img" aria-label="${label}" title="${label}"></i>`;
};

const RELATIONS = {
    ally: ["ally", "You are allies"],
    peace: ["peace", "You have signed peace"],
    war: ["war", "You are at war: one of you attacked the other"],
};

/** How the player stands to a commander: nothing for those who are neither friend nor enemy. */
export const Relation = (view, id) => {
    const relation = relationOf(view.player, id, { tag: view.tags.get(id), now: view.now });
    if (!relation) return "";
    const [label, title] = RELATIONS[relation];
    return html`<small class="relation ${relation}" title="${title}">${label}</small>`;
};

/** The mark of a player; it has to be inside World(). */
export const Status = (view, id) =>
    html`<span class="status" ${hx({ sseSwap: statusEvent(id), target: "this", swap: "innerHTML" })}
            >${StatusMark(id === view.player.id || view.online.has(id))}</span
        >${view.bots.has(id) && html`<small class="cpu" title="Computer player">CPU</small>`}${
            view.tags.has(id) &&
            html`<small class="tag" title="Alliance">[${view.tags.get(id)}]</small>`
        }${Relation(view, id)}`;

/**
 * What follows the `world` channel: only the pages that show something of it,
 * because a browser opens few connections to one server. The latest events
 * are sent again on connecting, for those that came after the page was made.
 */
export const World = (req, body) => {
    const token = streamToken(WORLD_CHANNEL, { ttlSeconds: 12 * 3600 });
    const url = `/stream/${req.context.tenant}/${WORLD_CHANNEL}?replay=50&token=${token}`;
    return html`<div class="world" ${hx({ sseConnect: url })}>${body}</div>`;
};
