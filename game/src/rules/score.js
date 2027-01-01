// Points: one for every 1000 resources spent, as in OGameX's
// HighscoreService (MIT; see ../../LICENSE.ogamex).
import { costOf } from "./build.js";
import { total } from "./resources.js";

export function spentOnLevels(levels = {}) {
    let sum = 0;
    for (const [id, level] of Object.entries(levels))
        for (let n = 1; n <= level; n += 1) sum += total(costOf(id, n));
    return sum;
}

export function spentOnUnits(units = {}) {
    let sum = 0;
    for (const [id, count] of Object.entries(units)) sum += count * total(costOf(id));
    return sum;
}

const points = (spent) => Math.floor(spent / 1000);

/** `{ total, economy, research, military }` of a player's planets, research and flying ships. */
export function score({ planets = [], research = {}, flying = [] }) {
    const economy = planets.reduce((sum, planet) => sum + spentOnLevels(planet.buildings), 0);
    const units = [...planets.map((planet) => planet.units), ...flying];
    const military = units.reduce((sum, owned) => sum + spentOnUnits(owned), 0);
    const science = spentOnLevels(research);
    return {
        total: points(economy + military + science),
        economy: points(economy),
        research: points(science),
        military: points(military),
    };
}
