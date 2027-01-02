// Workflows game-mission and game-return, state "land": ships and cargo are
// back on the planet they came from.
import { transaction } from "tagline:data";
import { land } from "../world/missions/flight.js";
import { universeOf } from "../world/store.js";

export function handler({ missionId }, context) {
    const { runId: run } = context.workflow;
    return transaction((tx) => land(tx, { missionId, run, universe: universeOf(tx) }));
}
