// Transport: leaves its cargo at a planet, and flies home.
import { add, resources } from "../../rules/resources.js";
import { placeOf, savePlanet } from "../planets.js";
import { turnBack } from "./flight.js";
import { tellBoth } from "./reports.js";

/** Why the fleet may not leave, or null. */
export const objection = ({ planet }) => (planet ? null : "There is no planet at that place.");

export function arrive(arrival) {
    const { tx, missionId, mission, at, current } = arrival;
    if (!current) return turnBack(tx, missionId, mission, at);
    const { planet, events } = current;
    savePlanet(
        tx,
        mission.to,
        { ...planet, resources: add(planet.resources, mission.cargo) },
        events,
    );
    tellBoth(arrival, `${mission.ownerName} delivered cargo to ${placeOf(planet)}`, {
        cargo: mission.cargo,
    });
    return turnBack(tx, missionId, { ...mission, cargo: resources() }, at);
}
