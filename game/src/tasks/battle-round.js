// Workflow game-mission, state "round": fights one round of a battle and
// shows it to both players at once.
import { transaction } from "tagline:data";
import { fightNext } from "../world/battles.js";
import { universeOf } from "../world/store.js";
import { pushedFrom } from "../views/pushed.js";

export function handler({ missionId, round }, context) {
    return transaction((tx) => ({
        missionId,
        ...fightNext(tx, {
            missionId,
            round,
            universe: universeOf(tx),
            now: Date.now(),
            show: pushedFrom(context),
        }),
    }));
}
