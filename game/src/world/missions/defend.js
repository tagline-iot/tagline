// Defend: stays at the planet of an ally, and fights there.
import { countUnits } from "../../rules/combat.js";
import { move } from "../../rules/fleet-state.js";
import { areAllies } from "../../rules/friends.js";
import { resources } from "../../rules/resources.js";
import { join } from "../../rules/units.js";
import { MAX_UNITS, placeOf } from "../planets.js";
import { playerNow } from "../players.js";
import { saveMission, standing, turnBack, unload } from "./flight.js";
import { guestsAt } from "./guests.js";
import { tellBoth } from "./reports.js";

// The allies' ships at one planet: with its own, a battle fits its limits.
const MOST_GUESTS = MAX_UNITS / 2;

/** Why the fleet may not leave, or null. */
export function objection({ planet, mine, ally }) {
    if (!planet) return "There is no planet at that place.";
    if (mine) return "Use Deploy for your own planets.";
    return ally ? null : "You can only defend allies: members of your alliance, or by a pact.";
}

export function arrive(arrival) {
    const { tx, missionId, mission, at, current, player } = arrival;
    const owner = current && playerNow(tx, current.planet.ownerId, at);
    const back = (why) => {
        tellBoth(
            { ...arrival, current: null },
            `Your fleet turns back from ${mission.toName}: ${why}`,
        );
        return turnBack(tx, missionId, mission, at);
    };
    if (!owner || !areAllies(player, owner)) return back("no ally lives there");
    const guests = guestsAt(tx, mission.to).map(({ data }) => data.units);
    if (countUnits(join(...guests, mission.units)) > MOST_GUESTS)
        return back("the orbit is full of allies");
    unload(tx, mission.to, current, { ...mission, units: {} });
    const holding = {
        ...move(mission, "hold"),
        cargo: resources(),
        targetOwnerId: owner.id,
        battle: null,
    };
    saveMission(tx, missionId, holding);
    tellBoth(arrival, `The fleet of ${mission.ownerName} defends ${placeOf(current.planet)}`, {
        units: mission.units,
    });
    return standing(missionId, holding);
}
