// Workflow game-queue, state "advance": the building, the units or the
// research a run waited for are done. Returns the queue's next deadline, or
// null, which ends the run.
import { transaction } from "tagline:data";
import { followPlanet } from "../world/planets.js";
import { followPlayer } from "../world/players.js";
import { universeOf } from "../world/store.js";

export function handler({ queue, id }, context) {
    const { runId: run } = context.workflow;
    return transaction((tx) => {
        const step = { id, queue, run, universe: universeOf(tx), now: Date.now() };
        return queue === "research" ? followPlayer(tx, step) : followPlanet(tx, step);
    });
}
