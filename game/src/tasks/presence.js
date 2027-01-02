// Stream trigger on player-*, connect and disconnect: a page was opened or
// closed. A page that is opened is shown at once; one that is closed only
// after a moment (workflow game-absence), as the next page may follow.
import { transaction } from "tagline:data";
import { pushedFrom } from "../views/pushed.js";
import { pageChanged } from "../world/presence.js";

export function handler({ channel, kind }, context) {
    const id = channel.slice("player-".length);
    transaction((tx) => pageChanged(tx, { id, kind, now: Date.now(), show: pushedFrom(context) }));
}
