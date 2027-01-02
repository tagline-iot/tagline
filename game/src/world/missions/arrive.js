// A fleet is at its target: its mission says what happens.
import { parseCoordinate } from "../../rules/fleet.js";
import { openBattle } from "../battles.js";
import { planetNow } from "../planets.js";
import { playerNow } from "../players.js";
import { MISSIONS, read } from "../store.js";
import { standing } from "./flight.js";
import { MISSIONS_BY_TYPE } from "./types.js";

/**
 * The fleet is at its target. Runs in the workflow, at least once: a second
 * time the mission is no longer outbound, and only its standing is returned.
 */
export function arrive(tx, { missionId, run, universe }) {
    const mission = read(tx, MISSIONS, missionId);
    // Called back, or handed to another run by the repair job.
    if (!mission || mission.run !== run) return standing(missionId, null);
    if (mission.status !== "outbound") {
        return mission.status === "fighting"
            ? { ...standing(missionId, mission), ...openBattle(tx, { missionId, mission }) }
            : standing(missionId, mission);
    }
    // The world as it was on arrival, however late this step runs.
    const at = mission.arrivesAt;
    const target = parseCoordinate(mission.to);
    const current = planetNow(tx, mission.to, universe, at);
    const player = playerNow(tx, mission.ownerId, at);
    const arrival = { tx, missionId, mission, at, target, current, player, universe };
    return MISSIONS_BY_TYPE[mission.type].arrive(arrival);
}
