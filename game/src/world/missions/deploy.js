// Deploy: ships and cargo move to another planet of the same commander.
import { placeOf } from "../planets.js";
import { endMission, turnBack, unload } from "./flight.js";
import { tellBoth } from "./reports.js";

/** Why the fleet may not leave, or null. */
export const objection = ({ mine }) => (mine ? null : "You can only deploy to your own planets.");

export function arrive(arrival) {
    const { tx, missionId, mission, at, current } = arrival;
    if (current?.planet.ownerId !== mission.ownerId) return turnBack(tx, missionId, mission, at);
    unload(tx, mission.to, current, mission);
    tellBoth(arrival, `Your fleet is stationed at ${placeOf(current.planet)}`, {
        units: mission.units,
        cargo: mission.cargo,
    });
    return endMission(tx, missionId, mission);
}
