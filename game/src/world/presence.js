// Who is here. The stream hub knows it: a commander is online while a page of
// theirs has its stream open, and streamSubscribers() asks the hub. Nothing
// is stored that a crash could leave wrong.
//
//   game_presence/<player id>  { name, face, seenAt }   when they last came or left
//
// Changes are pushed to the `world` channel as events named "status-<player
// id>" with the new mark as HTML, so that a page changes the marks it shows
// without asking the server.
import { db } from "tagline:data";
import { streamSubscribers } from "tagline:events";
import { start } from "tagline:workflow";
import { faceOf } from "../rules/people.js";
import { playerChannel, tellWorld } from "./live.js";
import { MEMBER_LIST } from "./diplomacy.js";
import { ALLIANCES, BOTS, PLAYERS, PRESENCE, read } from "./store.js";

// Someone who was away longer has left the lists of open pages.
const AWAY_MS = 10 * 60_000;

/** The ids of the people who are online. */
export const onlinePeople = () =>
    new Set(
        Object.keys(streamSubscribers(playerChannel("*"))).map((channel) =>
            channel.slice(playerChannel("").length),
        ),
    );

/**
 * `{ online, bots, tags }` for the marks of commanders: two sets of ids, and
 * the tag of the alliance by id. Computer
 * players have no page open; world/bots/ notes which of them are playing.
 */
export async function whoIsThere() {
    const bots = (await db.get(BOTS, "all"))?.data ?? { ids: [], online: [] };
    const { tags } = (await db.get(ALLIANCES, MEMBER_LIST))?.data ?? { tags: {} };
    return {
        online: new Set([...onlinePeople(), ...bots.online]),
        bots: new Set(bots.ids),
        tags: new Map(Object.entries(tags)),
    };
}

export function isOnline(id) {
    const channel = playerChannel(id);
    return (streamSubscribers(channel)[channel] ?? 0) > 0;
}

export const statusEvent = (id) => `status-${id}`;

/** A page connected or disconnected; `show` makes the HTML of the mark (views/pushed.js). */
export function pageChanged(tx, { id, kind, now, show }) {
    const player = read(tx, PLAYERS, id);
    if (!player) return;
    if (kind === "disconnect") {
        // Loading another page also disconnects. Look again in a moment.
        if (!isOnline(id)) start("game-absence", { id });
        return;
    }
    if (!isOnline(id)) return;
    const before = read(tx, PRESENCE, id);
    const face = faceOf(player);
    tx.db.set(PRESENCE, id, { name: player.name, face, seenAt: now });
    tellWorld(tx, statusEvent(id), show.mark(true));
    if (!before || before.face !== face || before.seenAt < now - AWAY_MS)
        tellWorld(tx, "commanders");
}

/** A while after a page was closed: if no other is open, the commander left. */
export function leave(tx, { id, now, show }) {
    const before = read(tx, PRESENCE, id);
    if (!before || isOnline(id)) return;
    tx.db.set(PRESENCE, id, { ...before, seenAt: now });
    tellWorld(tx, statusEvent(id), show.mark(false));
}
