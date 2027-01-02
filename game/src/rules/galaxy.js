// New planets: size and climate depend on the orbit, after OGameX's
// PlanetServiceFactory (MIT; see ../../LICENSE.ogamex).
import { between } from "./random.js";

// Orbit: smallest and largest number of fields, lowest and highest temperature.
const ORBITS = {
    1: [96, 172, 220, 260],
    2: [104, 176, 170, 210],
    3: [112, 182, 120, 160],
    4: [118, 208, 70, 110],
    5: [133, 232, 60, 100],
    6: [146, 242, 50, 90],
    7: [152, 248, 40, 80],
    8: [156, 252, 30, 70],
    9: [150, 246, 20, 60],
    10: [142, 232, 10, 50],
    11: [136, 210, 0, 40],
    12: [125, 186, -10, 30],
    13: [114, 172, -50, -10],
    14: [100, 168, -90, -50],
    15: [90, 164, -130, -90],
};

export const HOME_FIELDS = 163;

/** `{ fields, temperature, look }` of a new planet in this orbit. */
export function survey(position, random, { home = false } = {}) {
    const [smallest, largest, coldest, hottest] = ORBITS[position];
    const fields = between(random, smallest, largest);
    return {
        fields: home ? HOME_FIELDS : fields,
        temperature: between(random, coldest, hottest),
        look: climate(position),
    };
}

/** Which picture shows the planet. */
export function climate(position) {
    if (position <= 3) return "desert";
    if (position <= 6) return "jungle";
    if (position <= 9) return "ocean";
    if (position <= 12) return "ice";
    return "gas";
}

/** How many colonies astrophysics allows, the home planet included. */
export const planetLimit = (research = {}) => 1 + Math.ceil((research.astrophysics ?? 0) / 2);

/** The level of astrophysics that allows one more than now. */
export const levelForMore = (research) => 2 * planetLimit(research) - 1;

/** Why `player` can take no other planet, or null. */
export function noRoom({ planets, research }) {
    const limit = planetLimit(research);
    return planets.length < limit
        ? null
        : `You hold ${planets.length} of ${limit} planets: research astrophysics ${levelForMore(research)} to hold more.`;
}
