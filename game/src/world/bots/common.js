// What the parts of a computer player share: giving orders, and what it knows of
// the world, which is what its own pages would show.
import { db, transaction } from "tagline:data";
import { log } from "tagline:log";
import { MAP_IDS } from "../map.js";
import { BOTS, MAP, RANKINGS, read, Refusal, REPORTS } from "../store.js";

export const MINUTE = 60_000;

export const ALL = "all";

export const everyone = (tx) => ({
    ids: [],
    online: [],
    raids: {},
    spokeAt: 0,
    ...read(tx, BOTS, ALL),
});

/** Tries one order after the other until one is not refused; returns its name or null. */
export function firstOf(orders) {
    for (const [name, give] of orders) {
        try {
            transaction(give);
            return name;
        } catch (error) {
            // A person would read the message and try something else.
            if (!(error instanceof Refusal)) throw error;
            log.debug(`${name}: ${error.message}`);
        }
    }
    return null;
}

export async function wholeMap() {
    const blocks = await db.getMany(MAP, MAP_IDS);
    return Object.assign({}, ...blocks.map((block) => block?.data.planets));
}

export const rankingNow = async () => (await db.get(RANKINGS, "current"))?.data.players ?? [];

export async function ownReports(id, since) {
    const { docs } = await db.query(REPORTS, {
        where: [["playerId", "==", id]],
        orderBy: ["at", "desc"],
        limit: 20,
    });
    return docs.filter(({ data }) => data.at > since);
}
