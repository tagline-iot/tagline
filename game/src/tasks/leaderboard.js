// Cron worker, every minute: counts every player's points and writes the
// ranking as one document, so that the page reads one document however many
// players there are.
import { db } from "tagline:data";
import { publish } from "tagline:events";
import { faceOf } from "../rules/people.js";
import { score } from "../rules/score.js";
import { WORLD_CHANNEL } from "../world/live.js";
import { MISSIONS, PIRATES, PLANETS, PLAYERS, RANKINGS } from "../world/store.js";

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
        players.push({ id, name: data.name, face: faceOf(data), planets, ...points });
    }
    players.sort((a, b) => b.total - a.total || a.name.localeCompare(b.name));

    const before = (await db.get(RANKINGS, "current"))?.data.players ?? [];
    const places = new Map(before.map(({ id }, index) => [id, index]));
    const ranked = players.slice(0, TOP).map((player, index) => ({
        ...player,
        // Places gained since the last ranking; null for a new player.
        moved: places.has(player.id) ? places.get(player.id) - index : null,
    }));
    await db.set(RANKINGS, "current", { at: Date.now(), count: players.length, players: ranked });
    publish(`stream:${WORLD_CHANNEL}`, "ranking", "");
    return { players: players.length };
}
