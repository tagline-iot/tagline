// Live updates (ADR-0009): events on a player's own stream channel. They go
// through the tenant's outbox, so an event published in a transaction leaves
// only if the transaction commits.
//
// Three kinds:
// - "toast" carries HTML, which the page appends to its messages;
// - "planet", "fleet", "orders" and "reports" carry no data: they tell the parts of
//   the page that show such things to load themselves again. A page can then
//   never show something the player may not see, or an older state than the
//   database has. "seen" says that the list of reports was looked at;
// - on the `world` channel, "chat" and "status-<player id>" carry HTML too:
//   everyone sees the same, and hundreds of pages need not ask for it.
//   "map" carries nothing: a planet was founded, renamed or conquered, or its
//   loyalty fell.
import { publish } from "tagline:events";
import { PIRATES } from "./store.js";

export const WORLD_CHANNEL = "world";
export const playerChannel = (playerId) => `player-${playerId}`;

/** Sends an event to every page that follows the world, in the transaction `tx`. */
export const tellWorld = (tx, type, data = "") => tx.publish(`stream:${WORLD_CHANNEL}`, type, data);

/** Sends an event to a player, in the transaction `tx` or on its own. */
export function tell(tx, playerId, type, data = "") {
    if (!playerId || playerId === PIRATES) return;
    (tx?.publish ?? publish)(`stream:${playerChannel(playerId)}`, type, data);
}
