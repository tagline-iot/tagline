// Costs, prerequisites and building times, after OGameX's ObjectService and
// PlanetService (MIT; see ../../LICENSE.ogamex).
import { objectOf } from "./objects.js";
import { RESOURCES, scale } from "./resources.js";

/** What level `n` of a building or research costs, or one ship or defense. */
export function costOf(id, n = 1) {
    const { price, factor, roundTo = 1 } = objectOf(id);
    if (factor === undefined) return { ...price };
    const cost = scale(price, factor ** (n - 1));
    if (roundTo > 1)
        for (const name of RESOURCES) cost[name] = Math.round(cost[name] / roundTo) * roundTo;
    return cost;
}

/** The prerequisites that are not met yet, as [{ id, level, have }]. */
export function missing(id, buildings = {}, research = {}) {
    return Object.entries(objectOf(id).requires)
        .map(([need, level]) => ({
            id: need,
            level,
            have: (objectOf(need).kind === "research" ? research : buildings)[need] ?? 0,
        }))
        .filter(({ level, have }) => have < level);
}

// Durations in ms, at least one second at any speed.
const duration = (hours) => Math.max(1000, Math.trunc(hours * 3600) * 1000);

/** The time to build level `n` of a building. */
export function buildingTime(id, n, buildings = {}, { economySpeed = 1 } = {}) {
    const { metal, crystal } = costOf(id, n);
    const robots = 1 + (buildings.robot_factory ?? 0);
    // Low levels are quicker, except of the nanite factory itself.
    const early = id === "nano_factory" ? 1 : Math.max(4 - n / 2, 1);
    const nanites = 2 ** (buildings.nano_factory ?? 0);
    return duration((metal + crystal) / (2500 * early * robots * economySpeed * nanites));
}

/** The time to build one ship or defense. */
export function unitTime(id, buildings = {}, { economySpeed = 1 } = {}) {
    const yard = 1 + (buildings.shipyard ?? 0);
    const nanites = 2 ** (buildings.nano_factory ?? 0);
    return duration(objectOf(id).structure / (2500 * yard * economySpeed * nanites));
}

/** The time to research level `n`. */
export function researchTime(id, n, lab, { economySpeed = 1, researchSpeed = 1 } = {}) {
    const { metal, crystal } = costOf(id, n);
    return duration((metal + crystal) / (1000 * (1 + lab) * economySpeed * researchSpeed));
}
