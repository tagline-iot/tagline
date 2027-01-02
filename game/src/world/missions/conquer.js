// Conquer: an attack with a governor ship, which wears down the loyalty of the
// planet (world/conquest.js). On arrival it is an attack like any other.
import { noRoom } from "../../rules/galaxy.js";

/** Why the fleet may not leave, or null. */
export function objection({ player, units, planet, mine }) {
    if (!planet) return "There is no planet at that place.";
    if (mine) return "That planet is yours already.";
    if (planet.home) return "A homeworld cannot be conquered.";
    if (!units.governor_ship) return "Send a governor ship.";
    return noRoom(player);
}

export { arrive } from "./attack.js";
