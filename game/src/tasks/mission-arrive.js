// Workflow game-mission, state "arrive": the fleet does what it came for.
// Throws the code "busy" while another battle is fought at the target; the
// workflow's retry rule tries again until it is over.
import { transaction } from "tagline:data";
import { arrive } from "../world/missions/arrive.js";
import { universeOf } from "../world/store.js";

export function handler({ missionId }, context) {
    const { runId: run } = context.workflow;
    return transaction((tx) => arrive(tx, { missionId, run, universe: universeOf(tx) }));
}
