// Fills the universe with pirates. deploy.sh calls it with the admin login;
// calling it again adds only what is missing. It also draws the map anew.
//
//   { "systems": 20 }   systems 1 to 20 of galaxy 1 get a pirate planet each;
//                       without it, as many as the settings say
//   { "bots": 6 }       so many computer players take part; without it, as many
//                       as in the round before, or 6 in a new universe, and no
//                       change in a world that has some
import { db, transaction } from "tagline:data";
import { log } from "tagline:log";
import { MOST_BOTS, MOST_PIRATES } from "../rules/settings.js";
import { pushedFrom } from "../views/pushed.js";
import { haveBots, settleBots } from "../world/bots/roster.js";
import { catchUp } from "../world/experience.js";
import { foundPirates } from "../world/pirates.js";
import { rebuildMap } from "../world/map.js";
import { roundOf } from "../world/rounds.js";
import { PLANETS, PLAYERS, read, SETTINGS, universeOf } from "../world/store.js";

async function every(collection) {
    const docs = [];
    let cursor;
    do {
        const page = await db.query(collection, { limit: 200, cursor });
        docs.push(...page.docs);
        cursor = page.cursor;
    } while (cursor);
    return docs;
}

export async function handler({ systems = null, bots = null } = {}, context) {
    if (systems !== null && !(Number.isInteger(systems) && systems >= 0 && systems <= MOST_PIRATES))
        return { statusCode: 400, body: { error: `systems is 0 to ${MOST_PIRATES}` } };
    if (bots !== null && !(Number.isInteger(bots) && bots >= 0 && bots <= MOST_BOTS))
        return { statusCode: 400, body: { error: `bots is 0 to ${MOST_BOTS}` } };
    const now = Date.now();
    const founded = transaction((tx) => {
        const universe = universeOf(tx);
        const count = Math.min(systems ?? universe.pirates, universe.systems);
        if (systems !== null)
            tx.db.set(SETTINGS, "universe", { ...read(tx, SETTINGS, "universe"), pirates: count });
        return foundPirates(tx, count, now);
    });
    transaction((tx) => {
        if (bots === null && haveBots(tx)) return;
        settleBots(tx, {
            count: bots ?? roundOf(tx).bots ?? 6,
            universe: universeOf(tx),
            now,
            show: pushedFrom(context),
        });
    });
    // Read in several steps, so in a transaction of its own; a planet founded
    // in between is missed until the next deployment, and only on the map.
    const planets = await every(PLANETS);
    transaction((tx) => rebuildMap(tx, planets));
    // From before there were levels.
    const players = (await every(PLAYERS)).filter(({ data }) => (data.experience ?? null) === null);
    for (const { id } of players) transaction((tx) => catchUp(tx, id));
    log.info(`founded ${founded} pirate planets`);
    return { statusCode: 200, body: { founded } };
}
