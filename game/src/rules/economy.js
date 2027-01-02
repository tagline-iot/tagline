// What a planet produces and stores, after OGameX's PlanetService and
// BuildingObjects (MIT; see ../../LICENSE.ogamex).
//
// Nothing ticks. A planet stores its resources as they were at `updatedAt`,
// and settle() works out what they are at any later moment from the
// production per hour. Whatever changes the production (a finished mine, a
// lost battle) first settles the planet up to that moment.
import { boost } from "./people.js";
import { RESOURCES } from "./resources.js";

export const HOUR_MS = 3_600_000;
const BASIC_INCOME = { metal: 30, crystal: 15, deuterium: 0 };
// The bonus of the orbits closest to the best spot for each resource.
const METAL_BONUS = { 6: 1.17, 7: 1.23, 8: 1.35, 9: 1.23, 10: 1.17 };
const CRYSTAL_BONUS = { 1: 1.4, 2: 1.3, 3: 1.2 };
const PLASMA_BONUS = { metal: 0.01, crystal: 0.0066, deuterium: 0.0033 };

/**
 * What mines yield on a planet by its orbit and climate, 1 being ordinary: metal in
 * the middle orbits, crystal close to the star, deuterium where it is cold.
 */
export const yields = ({ position, temperature }) => ({
    metal: METAL_BONUS[position] ?? 1,
    crystal: CRYSTAL_BONUS[position] ?? 1,
    deuterium: Math.max(0, 1.44 - 0.004 * (temperature - 20)),
});

// From here on a planet is a good one for a resource. Deuterium: colder than
// any orbit in which homes are.
const GOOD = { metal: 1.1, crystal: 1.1, deuterium: 1.5 };
export const isGood = (name, share) => share >= GOOD[name];

const level = (levels, id) => levels?.[id] ?? 0;
const growth = (n) => n * 1.1 ** n;

/** What one store building holds. */
export const storageCapacity = (n) => 5000 * Math.floor(2.5 * Math.exp((20 * n) / 33));

export function storage(planet) {
    return {
        metal: storageCapacity(level(planet.buildings, "metal_store")),
        crystal: storageCapacity(level(planet.buildings, "crystal_store")),
        deuterium: storageCapacity(level(planet.buildings, "deuterium_store")),
    };
}

/** The energy one level `n` of a building gives (positive) or takes (negative). */
export function energyOf(building, n, research = {}) {
    switch (building) {
        case "solar_plant":
            return Math.floor(20 * growth(n));
        case "fusion_plant":
            return Math.floor(30 * n * (1.05 + 0.01 * level(research, "energy_technology")) ** n);
        case "metal_mine":
        case "crystal_mine":
            return -Math.ceil(10 * growth(n));
        case "deuterium_synthesizer":
            return -Math.ceil(20 * growth(n));
        default:
            return 0;
    }
}

/**
 * Production per hour: `{ perHour, energy: { produced, used }, factor }`.
 * `factor` is the share of the mines the energy keeps running, 0 to 1.
 */
export function production(planet, research = {}, { economySpeed = 1 } = {}, traits) {
    const of = (id) => level(planet.buildings, id);
    const rich = yields(planet);
    const mines = {
        metal: 30 * growth(of("metal_mine")),
        crystal: 20 * growth(of("crystal_mine")),
        deuterium: 10 * growth(of("deuterium_synthesizer")) * rich.deuterium,
    };
    const fusionBurns = Math.ceil(10 * growth(of("fusion_plant")) * economySpeed);

    // A fusion plant with nothing to burn gives no energy. It counts as
    // fuelled while there is deuterium in store or enough is being made.
    const energy = (withFusion) => {
        let produced = energyOf("solar_plant", of("solar_plant"));
        if (withFusion) produced += energyOf("fusion_plant", of("fusion_plant"), research);
        produced = Math.floor(boost(produced, traits, "energy"));
        const used = -["metal_mine", "crystal_mine", "deuterium_synthesizer"].reduce(
            (sum, id) => sum + energyOf(id, of(id)),
            0,
        );
        const factor = used === 0 ? 1 : Math.min(1, Math.floor((produced / used) * 100) / 100);
        return { produced, used, factor };
    };
    const compute = (withFusion) => {
        const { produced, used, factor } = energy(withFusion);
        const perHour = {};
        for (const name of RESOURCES) {
            const mine = Math.ceil(boost(mines[name] * economySpeed, traits, name)) * factor;
            const basic = BASIC_INCOME[name] * economySpeed;
            // That of deuterium is in its mine: the basic income has none.
            const bonus = name === "deuterium" ? 1 : rich[name];
            const plasma = 1 + PLASMA_BONUS[name] * level(research, "plasma_technology");
            perHour[name] = Math.floor(basic * bonus + mine * bonus * plasma);
        }
        if (withFusion) perHour.deuterium -= fusionBurns;
        return { perHour, energy: { produced, used }, factor };
    };
    const fuelled = compute(of("fusion_plant") > 0);
    if (fuelled.perHour.deuterium >= 0 || planet.resources.deuterium > 0) return fuelled;
    return compute(false);
}

/** Resources after `ms` of production: it stops at the storage limit, and what is above stays. */
export function accrue(planet, perHour, ms) {
    const limit = storage(planet);
    const next = {};
    for (const name of RESOURCES) {
        const have = planet.resources[name];
        const made = (perHour[name] * Math.max(0, ms)) / HOUR_MS;
        if (made < 0) next[name] = Math.max(0, have + made);
        else next[name] = have >= limit[name] ? have : Math.min(limit[name], have + made);
    }
    return next;
}
