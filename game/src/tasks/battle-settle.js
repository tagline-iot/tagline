// Workflow game-mission, state "settle": repairs, debris and loot, all in
// one transaction with the return of the survivors.
import { transaction } from "tagline:data";
import { settleBattle } from "../world/battles.js";
import { universeOf } from "../world/store.js";

export function handler({ missionId }) {
    return transaction((tx) =>
        settleBattle(tx, { missionId, universe: universeOf(tx), now: Date.now() }),
    );
}
