// Espionage: probes look at a planet, if they are not shot down before.
import { insight, probesLost, shotDown, spyLevel } from "../../rules/espionage.js";
import { loyaltyAt } from "../../rules/loyalty.js";
import { randomFrom } from "../../rules/random.js";
import { join } from "../../rules/units.js";
import { placeOf } from "../planets.js";
import { playerNow } from "../players.js";
import { report } from "../reports.js";
import { endMission, turnBack } from "./flight.js";
import { guestsAt } from "./guests.js";

/** Why the fleet may not leave, or null. */
export function objection({ units, planet, mine }) {
    if (Object.keys(units).some((id) => id !== "espionage_probe"))
        return "Only espionage probes can spy.";
    if (!planet) return "There is nothing to spy on at that place.";
    return mine ? "You cannot spy on your own planet." : null;
}

export function arrive({ tx, missionId, mission, at, current, universe }) {
    if (!current) return turnBack(tx, missionId, mission, at);
    const { planet } = current;
    const owner = playerNow(tx, planet.ownerId, at);
    const spy = playerNow(tx, mission.ownerId, at);
    const lead = spyLevel(owner) - spyLevel(spy);
    const guests = guestsAt(tx, mission.to).map(({ data }) => data.units);
    const units = join(planet.units, ...guests);
    // Whoever is there shoots before the probes have seen anything.
    const probes = mission.units.espionage_probe;
    const lost = probesLost(probes, shotDown(units, lead), randomFrom(`${missionId}:probes`));
    const left = probes - lost;
    const seen = insight(left, lead);
    const place = placeOf(planet);
    report(tx, `${missionId}-arrived`, mission.ownerId, {
        kind: "spy",
        title: left > 0 ? `Espionage of ${place}` : `Your probes were shot down at ${place}`,
        at,
        target: mission.to,
        owner: planet.ownerName,
        face: planet.ownerFace ?? null,
        probes,
        lost,
        ...(left > 0 && {
            resources: planet.resources,
            loyalty: Math.floor(loyaltyAt(planet, universe, at)),
            units: seen.units ? units : null,
            buildings: seen.buildings ? planet.buildings : null,
            research: seen.research ? (owner?.research ?? {}) : null,
        }),
    });
    report(tx, `${missionId}-visited`, planet.ownerId, {
        kind: "spied",
        title: `Espionage probes from ${mission.fromName} were ${left > 0 ? "seen" : "shot down"} at ${place}`,
        at,
        probes,
        lost,
    });
    if (left === 0) return endMission(tx, missionId, mission);
    return turnBack(tx, missionId, { ...mission, units: { espionage_probe: left } }, at);
}
