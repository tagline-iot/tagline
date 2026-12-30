// What the map shows of every planet, kept in a few documents. The
// planets themselves hold far more and change with every order: reading them
// all for each visit to the galaxy page would cost more the more players
// there are.
//
//   game_map/<galaxy>-<block> = { planets: { "1-42-8": { name, ownerId, look } } }
//
// A block is 50 systems, so that a document stays far below the 256 KiB one may
// have, even with a planet at every position.
//
// A planet is written here in the transaction that founds, renames or
// conquers it. deploy.sh runs rebuildMap() for worlds older than this.
import { GALAXIES, SYSTEMS } from "../rules/fleet.js";
import { tellWorld } from "./live.js";
import { MAP, read } from "./store.js";

const BLOCK = 50;

const blockOf = (planetId) => {
    const [galaxy, system] = planetId.split("-");
    return `${galaxy}-${Math.floor((system - 1) / BLOCK)}`;
};

export const MAP_IDS = Array.from({ length: GALAXIES }, (_, galaxy) =>
    Array.from({ length: Math.ceil(SYSTEMS / BLOCK) }, (_, block) => `${galaxy + 1}-${block}`),
).flat();

const entry = ({ name, ownerId, look }) => ({ name, ownerId, look });

/** Puts a planet on the map, as it is now, and tells every page that shows one. */
export function chart(tx, id, planet) {
    const block = blockOf(id);
    const planets = { [id]: entry(planet) };
    if (read(tx, MAP, block)) tx.db.update(MAP, block, { planets });
    else tx.db.create(MAP, block, { planets });
    tellWorld(tx, "map");
}

/** Writes the whole map anew from `docs`, every planet there is. */
export function rebuildMap(tx, docs) {
    const blocks = Object.groupBy(docs, ({ id }) => blockOf(id));
    for (const block of MAP_IDS) {
        const found = blocks[block] ?? [];
        const planets = Object.fromEntries(found.map(({ id, data }) => [id, entry(data)]));
        if (found.length > 0 || read(tx, MAP, block)) tx.db.set(MAP, block, { planets });
    }
}
