// What the pages show, read from the database as it is this moment.
import { db, transaction } from "tagline:data";
import { HttpError } from "tagline:http";
import { parseCoordinate, planetId } from "../rules/fleet.js";
import {
    ALLIANCE,
    allianceRoom,
    conversationsOf,
    markRead,
    roomOf,
    unreadOf,
} from "../world/chat.js";
import { MEMBER_LIST } from "../world/diplomacy.js";
import { MAP_IDS } from "../world/map.js";
import { planetNow } from "../world/planets.js";
import { playerNow } from "../world/players.js";
import { whoIsThere } from "../world/presence.js";
import { markSeen, unseenOf } from "../world/reports.js";
import { roundOf } from "../world/rounds.js";
import {
    ALLIANCES,
    BATTLES,
    DEBRIS,
    MAP,
    MESSAGES,
    MISSIONS,
    OFFERS,
    PIRATES,
    PLANETS,
    PLAYERS,
    PRESENCE,
    RANKINGS,
    read,
    REPORTS,
    ROUNDS,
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
        const unseen = unseenOf(tx, playerId);
        const round = roundOf(tx);
        const { planet } = current;
        return { id: wanted, now, universe, round, player, planet, unread, unseen };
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

/** The system the galaxy page is about; an address that names none means the planet's own. */
function systemOf({ id, query }) {
    const { galaxy, system } =
        parseCoordinate(`${query.galaxy}-${query.system}-1`) ?? parseCoordinate(id);
    return { galaxy, system };
}

export async function loadSystem(view) {
    const { galaxy, system } = systemOf(view);
    const places = await loadPlaces(everyPosition(galaxy, system));
    return { galaxy, system, places, ...(await whoIsThere()) };
}

async function loadPlaces(coordinates) {
    const ids = coordinates.map(planetId);
    const [planets, fields] = await Promise.all([
        db.getMany(PLANETS, ids),
        db.getMany(DEBRIS, ids),
    ]);
    const owners = [...new Set(planets.flatMap((found) => found?.data.ownerId ?? []))];
    const players = await db.getMany(PLAYERS, owners);
    const until = new Map(
        owners.map((id, index) => [id, players[index]?.data.protectedUntil ?? 0]),
    );
    return coordinates.map((coordinate, index) => {
        const planet = planets[index]?.data ?? null;
        return {
            coordinate,
            planet: planet && { ...planet, protectedUntil: until.get(planet.ownerId) },
            debris: fields[index]?.data ?? null,
        };
    });
}

/** The planet at `coordinate`, or null. */
export const planetAt = async (coordinate) =>
    (await db.get(PLANETS, planetId(coordinate)))?.data ?? null;

export async function loadPlace({ query }) {
    const coordinate = parseCoordinate(query.at);
    if (!coordinate) throw new HttpError(404, "no such place");
    const [place] = await loadPlaces([coordinate]);
    return { place, ...(await whoIsThere()) };
}

/** Every planet there is, with what the map shows of it. */
export async function loadMap(view) {
    const blocks = await db.getMany(MAP, MAP_IDS);
    const planets = Object.assign({}, ...blocks.map((block) => block?.data.planets));
    return { ...systemOf(view), planets, ...(await whoIsThere()) };
}

export const loadFlights = async (view) => ({
    ...systemOf(view),
    missions: await loadMissions(view.player.id),
});

/** The latest reports; whoever loads them has seen them. */
export async function loadReports(playerId) {
    transaction((tx) => markSeen(tx, playerId));
    const { docs } = await db.query(REPORTS, {
        where: [["playerId", "==", playerId]],
        orderBy: ["at", "desc"],
        limit: 50,
    });
    return { reports: docs, unseen: 0 };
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
    if (id === ALLIANCE && player.alliance) return { peer: { id, name: "Your alliance" } };
    const found =
        id === PIRATES || id === player.id ? null : transaction((tx) => read(tx, PLAYERS, id));
    if (!found) throw new HttpError(404, "no such commander");
    return { peer: { id, name: found.name } };
}

/** The latest messages of the room, newest first; reading them marks them read. */
export async function loadLog(view) {
    const { peer } = loadPeer(view);
    if (peer && peer.id !== ALLIANCE) transaction((tx) => markRead(tx, view.player.id, peer.id));
    const { id, alliance } = view.player;
    const room = peer?.id === ALLIANCE ? allianceRoom(alliance) : roomOf(id, peer?.id);
    const { docs } = await db.query(MESSAGES, {
        where: [["room", "==", room]],
        orderBy: ["at", "desc"],
        limit: 100,
    });
    return { peer, messages: docs };
}

export const loadConversations = (view) => ({
    ...loadPeer(view),
    conversations: transaction((tx) => conversationsOf(tx, view.player.id)),
});

export async function loadAlliance({ player }) {
    const found = player.alliance ? await db.get(ALLIANCES, player.alliance) : null;
    return { alliance: found?.data ?? null };
}

export async function loadDiplomacy(view) {
    const { docs } = await db.query(ALLIANCES, { limit: 100 });
    const alliances = docs.filter(({ id }) => id !== MEMBER_LIST);
    return { alliances, ...(await loadAlliance(view)), ...(await whoIsThere()) };
}

export async function loadOffers() {
    const { docs } = await db.query(OFFERS, { orderBy: ["at", "desc"], limit: 100 });
    return { offers: docs, ...(await whoIsThere()) };
}

/** Those who were here last, and who of them is now. */
export async function loadCommanders() {
    const { docs } = await db.query(PRESENCE, { orderBy: ["seenAt", "desc"], limit: 50 });
    return { commanders: docs, ...(await whoIsThere()) };
}

export const loadRanking = async () => (await db.get(RANKINGS, "current"))?.data ?? null;

/** The rounds that are over, the latest first. */
export async function loadHistory() {
    const { docs } = await db.query(ROUNDS, { limit: 100 });
    return docs
        .filter(({ data }) => "commanders" in data)
        .map(({ data }) => data)
        .sort((a, b) => b.number - a.number);
}
