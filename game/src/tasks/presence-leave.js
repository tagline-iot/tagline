// Workflow game-absence, state "leave": the pause after a page was closed is over.
import { transaction } from "tagline:data";
import { pushedFrom } from "../views/pushed.js";
import { leave } from "../world/presence.js";

export function handler({ id }, context) {
    transaction((tx) => leave(tx, { id, now: Date.now(), show: pushedFrom(context) }));
}
