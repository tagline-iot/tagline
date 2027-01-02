// The planets of pirates: one each in the first systems of galaxy 1. Where it
// is and what guards it follow from the number of the system alone.
import { planetId } from "../rules/fleet.js";
import { captainFace, captainOf, CAPTAINS } from "../rules/people.js";
import { between, randomFrom } from "../rules/random.js";
import { MOST_PIRATES } from "../rules/settings.js";
import { foundPlanet } from "./players.js";
import { PIRATES, PLANETS, PLAYERS, read } from "./store.js";

const PLACES = [3, 7, 11, 12, 13];

function hideout(system) {
    const random = randomFrom(`pirates-${system}`);
    const position = PLACES[between(random, 0, PLACES.length - 1)];
    return { random, coordinate: { galaxy: 1, system, position } };
}

/** Founds the planets that are missing in systems 1 to `count`; returns how many. */
export function foundPirates(tx, count, now) {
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
    let founded = 0;
    for (let system = 1; system <= count; system += 1) {
        const { random, coordinate } = hideout(system);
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
        founded += 1;
    }
    return founded;
}

/**
 * Removes those beyond system `count`, unless somebody has conquered them or is
 * fighting there. Fleets on their way find nothing and turn back.
 */
export function removePirates(tx, count) {
    let removed = 0;
    for (let system = count + 1; system <= MOST_PIRATES; system += 1) {
        const id = planetId(hideout(system).coordinate);
        const planet = read(tx, PLANETS, id);
        if (planet?.ownerId !== PIRATES || planet.battle) continue;
        tx.db.delete(PLANETS, id);
        removed += 1;
    }
    return removed;
}

/** Puts pirates' ships and defenses back up to strength, a tenth at a time. */
export function reinforce(planet) {
    if (planet.ownerId !== PIRATES || planet.battle || !planet.garrison) return null;
    const units = { ...planet.units };
    let changed = false;
    for (const [id, full] of Object.entries(planet.garrison)) {
        const have = units[id] ?? 0;
        if (have >= full) continue;
        units[id] = Math.min(full, have + Math.ceil(full / 10));
        changed = true;
    }
    return changed ? { ...planet, units } : null;
}
