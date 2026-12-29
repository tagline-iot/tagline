// Stream trigger on player-*, connect and disconnect: a page was opened or
// closed. A page that is opened is shown at once; one that is closed only
// after a moment (workflow game-absence), as the next page may follow.
import { transaction } from "tagline:data";
import { StatusMark } from "../views/status.js";
import { pageChanged } from "../world/presence.js";

export function handler({ channel, kind }) {
    const id = channel.slice("player-".length);
    const mark = (online) => String(StatusMark(online));
    transaction((tx) => pageChanged(tx, { id, kind, now: Date.now(), mark }));
}
