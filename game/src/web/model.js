// What the pages show, read from the database as it is this moment.
import { db, transaction } from "tagline:data";
import { HttpError } from "tagline:http";
import { parseCoordinate, planetId } from "../rules/fleet.js";
import { conversationsOf, markRead, roomOf, unreadOf } from "../world/chat.js";
import { planetNow } from "../world/planets.js";
import { playerNow } from "../world/players.js";
import { onlineNow } from "../world/presence.js";
import {
    BATTLES,
    DEBRIS,
    MESSAGES,
    MISSIONS,
    PIRATES,
    PLANETS,
    PLAYERS,
    PRESENCE,
    RANKINGS,
    read,
    REPORTS,
    universeOf,
} from "../world/store.js";
import { everyPosition } from "../views/space.js";

/** The player does not hold the planet of the address. */
export class NoSuchPlanet extends HttpError {
    constructor() {
        super(404, "no such planet");
    }
}

/** The player and one of their planets, up to date but not saved. */
export function loadView(playerId, id) {
    const now = Date.now();
    return transaction((tx) => {
        const universe = universeOf(tx);
        const player = playerNow(tx, playerId, now);
        const wanted = id ?? player?.home;
        const current = player && planetNow(tx, wanted, universe, now);
        if (current?.planet.ownerId !== playerId) throw new NoSuchPlanet();
        const unread = unreadOf(tx, playerId);
        return { id: wanted, now, universe, player, planet: current.planet, unread };
    });
}

/** The player's fleets and the ones flying to the player, soonest first. */
export async function loadMissions(playerId) {
    const [own, others] = await Promise.all(
        ["ownerId", "targetOwnerId"].map((field) =>
            db.query(MISSIONS, { where: [[field, "==", playerId]], limit: 100 }),
        ),
    );
    const coming = others.docs.filter(
        ({ data }) => data.ownerId !== playerId && data.status !== "returning",
    );
    return [...own.docs, ...coming].sort((a, b) => a.data.dueAt - b.data.dueAt);
}

export async function loadSystem(view) {
    const { query } = view;
    const here = parseCoordinate(view.id);
    // An address that names no system shows the planet's own.
    const wanted = parseCoordinate(`${query.galaxy}-${query.system}-1`) ?? here;
    const { galaxy, system } = wanted;
    const ids = everyPosition(galaxy, system).map(planetId);
    const [planets, fields] = await Promise.all([
        db.getMany(PLANETS, ids),
        db.getMany(DEBRIS, ids),
    ]);
    const places = everyPosition(galaxy, system).map((coordinate, index) => ({
        coordinate,
        planet: planets[index]?.data ?? null,
        debris: fields[index]?.data ?? null,
    }));
    return { galaxy, system, places, online: onlineNow() };
}

export async function loadReports(playerId) {
    const { docs } = await db.query(REPORTS, {
        where: [["playerId", "==", playerId]],
        orderBy: ["at", "desc"],
        limit: 50,
    });
    return docs;
}

export async function openReport(playerId, id) {
    const found = await db.get(REPORTS, id);
    if (found?.data.playerId !== playerId) throw new HttpError(404, "no such report");
    if (!found.data.read) await db.update(REPORTS, id, { read: true });
    const { battleId } = found.data.details;
    const battle = battleId ? await db.get(BATTLES, battleId) : null;
    return { report: found.data, battle: battle?.data ?? null };
}

/** The other player of a conversation (`?with=<id>`), or null for the room of everyone. */
export function loadPeer({ player, query }) {
    const id = query.with;
    if (!id) return { peer: null };
    const found =
        id === PIRATES || id === player.id ? null : transaction((tx) => read(tx, PLAYERS, id));
    if (!found) throw new HttpError(404, "no such commander");
    return { peer: { id, name: found.name } };
}

/** The latest messages of the room, newest first; reading them marks them read. */
export async function loadLog(view) {
    const { peer } = loadPeer(view);
    if (peer) transaction((tx) => markRead(tx, view.player.id, peer.id));
    const { docs } = await db.query(MESSAGES, {
        where: [["room", "==", roomOf(view.player.id, peer?.id)]],
        orderBy: ["at", "desc"],
        limit: 100,
    });
    return { peer, messages: docs };
}

export const loadConversations = (view) => ({
    ...loadPeer(view),
    conversations: transaction((tx) => conversationsOf(tx, view.player.id)),
});

/** Those who were here last, and who of them is now. */
export async function loadCommanders() {
    const { docs } = await db.query(PRESENCE, { orderBy: ["seenAt", "desc"], limit: 50 });
    return { commanders: docs, online: onlineNow() };
}

export const loadRanking = async () => (await db.get(RANKINGS, "current"))?.data ?? null;
