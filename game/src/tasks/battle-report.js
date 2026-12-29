// Workflow game-mission, the two branches of "reports": the report of a
// battle for one side. `side` is set by the branch's pass state.
import { transaction } from "tagline:data";
import { reportBattle } from "../world/battles.js";

export function handler({ missionId, side }) {
    transaction((tx) => reportBattle(tx, { missionId, side }));
    return side;
}
