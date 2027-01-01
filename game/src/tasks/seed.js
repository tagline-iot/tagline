// Fills the universe with pirates. deploy.sh calls it with the admin login;
// calling it again adds only what is missing. It also draws the map anew.
//
//   { "systems": 20 }   systems 1 to 20 of galaxy 1 get a pirate planet each
//   { "bots": 6 }       so many computer players take part; without it, as many
//                       as in the round before, or 6 in a new universe, and no
//                       change in a world that has some
import { db, transaction } from "tagline:data";
import { log } from "tagline:log";
import { planetId } from "../rules/fleet.js";
import { captainFace, captainOf, CAPTAINS } from "../rules/people.js";
import { between, randomFrom } from "../rules/random.js";
import { haveBots, MOST_BOTS, settleBots } from "../world/bots.js";
import { catchUp } from "../world/experience.js";
import { foundPlanet } from "../world/players.js";
import { rebuildMap } from "../world/map.js";
import { roundOf } from "../world/rounds.js";
import { PIRATES, PLANETS, PLAYERS, read, universeOf } from "../world/store.js";

const PLACES = [3, 7, 11, 12, 13];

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

export async function handler({ systems = 20, bots = null } = {}) {
    if (!Number.isInteger(systems) || systems < 0 || systems > 100)
        return { statusCode: 400, body: { error: "systems is 0 to 100" } };
    if (bots !== null && !(Number.isInteger(bots) && bots >= 0 && bots <= MOST_BOTS))
        return { statusCode: 400, body: { error: `bots is 0 to ${MOST_BOTS}` } };
    const now = Date.now();
    const founded = transaction((tx) => {
        const pirates = { id: PIRATES, name: "Pirates" };
        if (!read(tx, PLAYERS, PIRATES))
            tx.db.create(PLAYERS, PIRATES, {
                name: pirates.name,
                planets: [],
                research: { weapon_technology: 1, shielding_technology: 1, armor_technology: 1 },
                researching: null,
                fleets: 0,
                dueAt: 0,
                createdAt: now,
            });
        let count = 0;
        for (let system = 1; system <= systems; system += 1) {
            const random = randomFrom(`pirates-${system}`);
            const position = PLACES[between(random, 0, PLACES.length - 1)];
            const coordinate = { galaxy: 1, system, position };
            const captain = captainOf(randomFrom(`captain-${system}`));
            const { title, base, hoard, garrison: guards } = CAPTAINS[captain];
            const leader = { captain, ownerName: title, ownerFace: captainFace(captain) };
            const there = read(tx, PLANETS, planetId(coordinate));
            if (there) {
                // From before pirates had captains; it keeps its guards.
                if (there.ownerId === PIRATES && !there.captain)
                    tx.db.update(PLANETS, planetId(coordinate), leader);
                continue;
            }
            // Stronger the further out.
            const strength = 1 + Math.floor(system / 4);
            const garrison = guards(strength, (from, to) => between(random, from, to));
            foundPlanet(tx, coordinate, pirates, {
                ...leader,
                name: `${base} ${system}`,
                resources: { metal: 5000 * hoard, crystal: 3000 * hoard, deuterium: 1000 * hoard },
                buildings: {
                    metal_mine: 5 + strength,
                    crystal_mine: 4 + strength,
                    deuterium_synthesizer: 2 + strength,
                    solar_plant: 8 + strength,
                    metal_store: 2,
                    crystal_store: 2,
                },
                units: garrison,
                garrison,
                now,
            });
            count += 1;
        }
        return count;
    });
    transaction((tx) => {
        if (bots === null && haveBots(tx)) return;
        settleBots(tx, { count: bots ?? roundOf(tx).bots ?? 6, universe: universeOf(tx), now });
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
