// Cron worker, every minute: counts every player's points and writes the
// ranking as one document, so that the page reads one document however many
// players there are. After the end of a round it counts once more, for the
// hall of fame, and then leaves the ranking as it is.
import { db, transaction } from "tagline:data";
import { publish } from "tagline:events";
import { levelOf } from "../rules/level.js";
import { faceOf } from "../rules/people.js";
import { phaseOf } from "../rules/rounds.js";
import { score } from "../rules/score.js";
import { WORLD_CHANNEL } from "../world/live.js";
import { isRecorded, recordRound, roundOf } from "../world/rounds.js";
import { ALLIANCES, MISSIONS, PIRATES, PLANETS, PLAYERS, RANKINGS } from "../world/store.js";

const TOP = 100;

async function* every(collection) {
    let cursor;
    do {
        const page = await db.query(collection, { limit: 100, cursor });
        yield* page.docs;
        cursor = page.cursor;
    } while (cursor);
}

export async function handler() {
    const now = Date.now();
    const round = transaction(roundOf);
    const phase = phaseOf(round, now);
    if (phase === "preparing") return null;
    if (phase === "over" && transaction((tx) => isRecorded(tx, round))) return null;
    const owned = new Map();
    const of = (id) => {
        if (!owned.has(id)) owned.set(id, { planets: [], flying: [] });
        return owned.get(id);
    };
    for await (const { data } of every(PLANETS))
        of(data.ownerId).planets.push({ buildings: data.buildings, units: data.units });
    for await (const { data } of every(MISSIONS)) of(data.ownerId).flying.push(data.units);

    const players = [];
    for await (const { id, data } of every(PLAYERS)) {
        if (id === PIRATES) continue;
        const points = score({ ...of(id), research: data.research });
        const planets = of(id).planets.length;
        const level = levelOf(data.experience);
        players.push({ id, name: data.name, face: faceOf(data), level, planets, ...points });
    }
    players.sort((a, b) => b.total - a.total || a.name.localeCompare(b.name));

    const before = (await db.get(RANKINGS, "current"))?.data.players ?? [];
    const places = new Map(before.map(({ id }, index) => [id, index]));
    const ranked = players.slice(0, TOP).map((player, index) => ({
        ...player,
        // Places gained since the last ranking; null for a new player.
        moved: places.has(player.id) ? places.get(player.id) - index : null,
    }));
    await db.set(RANKINGS, "current", { at: now, count: players.length, players: ranked });
    if (phase === "over") {
        const tag = round.winner.alliance;
        const alliance = tag ? (await db.get(ALLIANCES, tag))?.data : null;
        transaction((tx) => recordRound(tx, { round, players, alliance, now }));
    }
    publish(`stream:${WORLD_CHANNEL}`, "ranking", "");
    return { players: players.length };
}
