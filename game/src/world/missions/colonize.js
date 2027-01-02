// Colonize: a colony ship founds a planet on an empty place.
import { countUnits } from "../../rules/combat.js";
import { noRoom, planetLimit } from "../../rules/galaxy.js";
import { add, resources } from "../../rules/resources.js";
import { isWithin } from "../../rules/settings.js";
import { without } from "../../rules/units.js";
import { chart } from "../map.js";
import { foundPlanet, updatePlayer } from "../players.js";
import { PLANETS, read } from "../store.js";
import { endMission, turnBack } from "./flight.js";
import { tellBoth } from "./reports.js";

/** Why the fleet may not leave, or null. */
export function objection({ player, units, target, planet, universe }) {
    if (!units.colony_ship) return "Send a colony ship.";
    if (planet) return "That place is taken.";
    if (!isWithin(target, universe)) return "That place is beyond the edge of the universe.";
    return noRoom(player);
}

export function arrive(arrival) {
    const { tx, missionId, mission, at, target, current, player } = arrival;
    if (current || player.planets.length >= planetLimit(player.research)) {
        tellBoth(
            { ...arrival, current: null },
            `${mission.toName} could not be colonized: ${current ? "it is taken" : "you hold as many planets as you can"}`,
        );
        return turnBack(tx, missionId, mission, at);
    }
    const id = foundPlanet(tx, target, player, {
        name: "Colony",
        resources: add(resources(500, 500, 0), mission.cargo),
        now: at,
    });
    updatePlayer(tx, player.id, { planets: [...player.planets, id] });
    chart(tx, id, read(tx, PLANETS, id));
    tellBoth(arrival, `A colony was founded at ${mission.toName}`, { planetId: id });
    // The colony ship becomes the colony; its escort flies home.
    const units = without(mission.units, { colony_ship: 1 });
    const rest = { ...mission, units, cargo: resources() };
    if (countUnits(units) === 0) return endMission(tx, missionId, rest);
    return turnBack(tx, missionId, rest, at);
}
