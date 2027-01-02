// Standing orders: a fleet that sets out again and again, whenever its planet
// has the ships and the stores for it. Pure functions; world/standing.js sends it.
//
//   order = { ownerId, from, to, type, units, cargo, percent,
//             keep      what stays on the planet, whatever is loaded
//             every     minutes from one launch to the next, at least
//             ... }
import { countUnits } from "./combat.js";
import { cargoSpace, fuelFor, parseCoordinate, planetId } from "./fleet.js";
import { objectOf, SHIPS } from "./objects.js";
import { add, RESOURCES, resources, total } from "./resources.js";

/** What can be repeated. To found or conquer a planet, or guard one, is done once. */
export const REPEATED = ["transport", "deploy", "attack", "spy", "recycle"];
const LOADED = new Set(["transport", "deploy"]);
export const SENT = SHIPS.filter((id) => id !== "colony_ship" && id !== "governor_ship");

/** How many a commander may have. */
export const MOST_ORDERS = 10;
const MINUTE = 60_000;
/** A week. */
export const LONGEST_PAUSE = 7 * 24 * 60;
const MOST = 1_000_000_000;

const isCount = (value) => Number.isSafeInteger(value) && value >= 0 && value <= MOST;
const number = (value) => String(value).replace(/\B(?=(\d{3})+(?!\d))/g, ",");

/** What is wrong with an order as it was filled in, as a sentence, or null. */
export function orderProblem(order, player) {
    const { type, from, to, units, cargo, keep, percent, every } = order;
    if (!REPEATED.includes(type)) return "This mission cannot be repeated.";
    const target = parseCoordinate(to);
    if (!target) return "Give a target such as 1:42:8.";
    if (planetId(target) === from) return "The target is the planet itself.";
    if (!Number.isInteger(percent / 10) || percent < 10 || percent > 100)
        return "The speed is 10 to 100 percent.";
    if (![units, cargo, keep].every((amounts) => Object.values(amounts).every(isCount)))
        return "Ships and resources are counted in whole units.";
    if (countUnits(units) === 0) return "Choose at least one ship.";
    if (Object.keys(units).some((id) => units[id] > 0 && !SENT.includes(id)))
        return "These ships cannot be sent by a standing order.";
    if (type === "spy" && countUnits(units) !== (units.espionage_probe ?? 0))
        return "Only espionage probes can spy.";
    if (type === "recycle" && !units.recycler) return "Send recyclers.";
    if (!LOADED.has(type) && total(cargo) > 0) return "Only Transport and Deploy carry cargo.";
    if (type === "transport" && total(cargo) === 0) return "Say what to transport.";
    if (total(cargo) > cargoSpace(units, player.research, player.traits))
        return "The cargo does not fit in these ships.";
    if (!Number.isInteger(every) || every < 0 || every > LONGEST_PAUSE)
        return `The pause is 0 to ${number(LONGEST_PAUSE)} minutes.`;
    return null;
}

/** When the next launch may be, by the clock alone. */
export const mayLaunchAt = ({ lastAt, every }) => (lastAt > 0 ? lastAt + every * MINUTE : 0);

/** What the planet lacks for the order, as a sentence, or null if it can be carried out. */
export function lacking({ units, cargo, keep, percent, to }, planet, player) {
    if (planet.battle) return "The planet is in battle.";
    const ships = Object.entries(units).filter(([id, count]) => (planet.units[id] ?? 0) < count);
    if (ships.length > 0) {
        const list = ships.map(([id, count]) => `${number(count)} ${objectOf(id).title}`);
        return `Waits until the planet has ${list.join(", ")}.`;
    }
    const target = parseCoordinate(to);
    const fuel = fuelFor(planet, target, units, player.research, percent, player.traits);
    const needed = add(add(cargo, keep), resources(0, 0, fuel));
    const short = RESOURCES.filter((name) => (planet.resources[name] ?? 0) < needed[name]);
    if (short.length === 0) return null;
    const list = short.map((name) => `${number(needed[name])} ${name}`);
    return `Waits until the planet has ${list.join(", ")}.`;
}
