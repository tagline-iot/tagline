// Schedule trigger, every 30 seconds: housekeeping of the universe.
//
// - Repair: deadlines that passed a while ago with nothing done about them.
//   Workflows are durable, so this finds work only when a run failed for
//   good, such as a task that kept throwing before a fixed version was
//   deployed.
// - Pirates rebuild what they lost.
// - Offers that nobody took go back to their sellers.
// - Old debris, reports, battles and chat messages are deleted.
//
// Each planet, player or mission is its own transaction, so one that fails
// does not hold back the others, and players never wait for the whole tick.
import { db, transaction } from "tagline:data";
import { log } from "tagline:log";
import { expireOffer } from "../world/market.js";
import { repairMission } from "../world/missions/flight.js";
import { reinforce } from "../world/pirates.js";
import { planetNow, repairPlanet, savePlanet } from "../world/planets.js";
import { repairPlayer } from "../world/players.js";
import {
    BATTLES,
    DEBRIS,
    MESSAGES,
    MISSIONS,
    OFFERS,
    PIRATES,
    PLANETS,
    PLAYERS,
    REPORTS,
    universeOf,
} from "../world/store.js";

const LATE_MS = 60_000;
// An invocation publishes at most 64 events, and a repair up to eight.
const REPAIRS = 5;
const DELETES = 100;

async function overdue(collection, repair, now) {
    const { docs } = await db.query(collection, {
        where: [
            ["dueAt", ">", 0],
            ["dueAt", "<", now - LATE_MS],
        ],
        orderBy: "dueAt",
        limit: REPAIRS,
    });
    let repaired = 0;
    for (const { id } of docs) {
        try {
            transaction((tx) => repair(tx, { id, universe: universeOf(tx), now }));
            repaired += 1;
        } catch (error) {
            log.error(`repair of ${collection}/${id} failed: ${error.message}`);
        }
    }
    return repaired;
}

async function deleteOlder(collection, field, before) {
    const where = [
        [field, ">", 0],
        [field, "<", before],
    ];
    const { docs } = await db.query(collection, { where, limit: DELETES });
    for (const { id } of docs) await db.delete(collection, id);
    return docs.length;
}

async function reinforcePirates(now) {
    const { docs } = await db.query(PLANETS, {
        where: [["ownerId", "==", PIRATES]],
        limit: 100,
    });
    let changed = 0;
    for (const { id, data } of docs) {
        if (!reinforce(data)) continue;
        transaction((tx) => {
            // Read again: a battle may have begun since the query.
            const current = planetNow(tx, id, universeOf(tx), now);
            const planet = current && reinforce(current.planet);
            if (planet) savePlanet(tx, id, planet, current.events);
        });
        changed += 1;
    }
    return changed;
}

async function expireOffers(now, before) {
    const { docs } = await db.query(OFFERS, { where: [["at", "<", before]], limit: REPAIRS });
    for (const { id } of docs)
        transaction((tx) => expireOffer(tx, { id, universe: universeOf(tx), now }));
    return docs.length;
}

export async function handler() {
    const now = Date.now();
    const universe = transaction(universeOf);
    const done = {
        planets: await overdue(PLANETS, repairPlanet, now),
        players: await overdue(PLAYERS, repairPlayer, now),
        missions: await overdue(MISSIONS, repairMission, now),
        pirates: await reinforcePirates(now),
        offers: await expireOffers(now, now - universe.reportDays * 86_400_000),
        debris: await deleteOlder(DEBRIS, "updatedAt", now - universe.debrisHours * 3_600_000),
        reports: await deleteOlder(REPORTS, "at", now - universe.reportDays * 86_400_000),
        messages: await deleteOlder(MESSAGES, "at", now - universe.reportDays * 86_400_000),
        battles: await deleteOlder(BATTLES, "endedAt", now - universe.reportDays * 86_400_000),
    };
    if (done.planets + done.players + done.missions > 0) log.warn("repaired overdue work", done);
    return done;
}
