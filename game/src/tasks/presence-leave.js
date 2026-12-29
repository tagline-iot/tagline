// Workflow game-absence, state "leave": the pause after a page was closed is over.
import { transaction } from "tagline:data";
import { StatusMark } from "../views/status.js";
import { leave } from "../world/presence.js";

export function handler({ id }) {
    const mark = (online) => String(StatusMark(online));
    transaction((tx) => leave(tx, { id, now: Date.now(), mark }));
}
