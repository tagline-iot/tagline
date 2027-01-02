// Attack: a battle, and loot for whoever wins it (world/battles.js).
import { move } from "../../rules/fleet-state.js";
import { areAllies, isAtPeace } from "../../rules/friends.js";
import { isProtected } from "../../rules/protection.js";
import { openBattle } from "../battles.js";
import { placeOf } from "../planets.js";
import { playerNow } from "../players.js";
import { saveMission, standing, turnBack } from "./flight.js";
import { tellBoth } from "./reports.js";

/** Why the fleet may not leave, or null. */
export function objection({ planet, mine }) {
    if (!planet) return "There is nothing to attack at that place.";
    return mine ? "You cannot attack your own planet." : null;
}

export function arrive(arrival) {
    const { tx, missionId, mission, at, current } = arrival;
    if (!current) return turnBack(tx, missionId, mission, at);
    // An earlier wave of the same player conquered it.
    if (current.planet.ownerId === mission.ownerId) {
        tellBoth(arrival, `${placeOf(current.planet)} is yours already; your fleet turns back`);
        return turnBack(tx, missionId, mission, at);
    }
    const owner = playerNow(tx, current.planet.ownerId, at);
    if (owner && areAllies(arrival.player, owner)) {
        tellBoth(
            arrival,
            `${owner.name} is an ally now; the fleet of ${mission.ownerName} turns back`,
        );
        return turnBack(tx, missionId, mission, at);
    }
    if (owner && isAtPeace(arrival.player, owner.id)) {
        tellBoth(
            arrival,
            `There is peace with ${owner.name}; the fleet of ${mission.ownerName} turns back`,
        );
        return turnBack(tx, missionId, mission, at);
    }
    // A beginner took it from pirates while the fleet was on its way.
    if (isProtected(owner, at)) {
        tellBoth(
            arrival,
            `${owner.name} is protected; the fleet of ${mission.ownerName} turns back`,
        );
        return turnBack(tx, missionId, mission, at);
    }
    // One battle at a time: the workflow retries this error until the
    // planet is free (game-mission.json, state "arrive").
    if (current.planet.battle)
        throw Object.assign(new Error(`${mission.toName} is already under attack`), {
            code: "busy",
        });
    const fighting = { ...move(mission, "fight"), targetOwnerId: current.planet.ownerId };
    saveMission(tx, missionId, fighting);
    return {
        ...standing(missionId, fighting),
        ...openBattle(tx, { missionId, mission: fighting, current }),
    };
}
