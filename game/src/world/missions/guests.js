// Fleets that hold at the planet of an ally.
import { move } from "../../rules/fleet-state.js";
import { areAllies } from "../../rules/friends.js";
import { playerNow } from "../players.js";
import { MISSIONS } from "../store.js";
import { flyHome } from "./flight.js";

/** The fleets of allies that hold at a planet, as `[{ id, data }]`. */
export function guestsAt(tx, planetId) {
    const { docs } = tx.db.query(MISSIONS, { where: [["to", "==", planetId]], limit: 100 });
    return docs.filter(({ data }) => data.status === "holding");
}

/** Sends a guest home if its owner and its host are not allies any more. */
export function partIfStrangers(tx, id, mission, now) {
    const owner = playerNow(tx, mission.ownerId, now);
    const host = playerNow(tx, mission.targetOwnerId, now);
    if (host && areAllies(owner, host)) return false;
    flyHome(tx, id, move(mission, "turnBack"), now + mission.flightMs);
    return true;
}

/** After a pact or a membership has ended: guests of and at the player go home. */
export function recallGuests(tx, playerId, now) {
    for (const field of ["ownerId", "targetOwnerId"]) {
        const { docs } = tx.db.query(MISSIONS, { where: [[field, "==", playerId]], limit: 100 });
        for (const { id, data } of docs)
            // Those in battle are looked at when it is over.
            if (data.status === "holding" && !data.battle) partIfStrangers(tx, id, data, now);
    }
}
