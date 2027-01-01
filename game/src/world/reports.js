// Reports to players. The id is built from what the report is about, so a
// workflow step that runs twice writes the same report twice, not two.
// A document trigger (tasks/notify.js) tells the player about each new one.
import { tell } from "./live.js";
import { INBOX, PIRATES, REPORTS, read } from "./store.js";

/** How many reports came since the player last looked at the list. */
export const unseenOf = (tx, playerId) => read(tx, INBOX, playerId)?.unseen ?? 0;

export function report(tx, id, playerId, { kind, title, at, ...details }) {
    if (!playerId || playerId === PIRATES) return;
    if (read(tx, REPORTS, id)) return;
    tx.db.set(REPORTS, id, { playerId, kind, title, at, read: false, details });
    // Counted here, so that the menu of every page need not query the reports.
    tx.db.set(INBOX, playerId, { unseen: unseenOf(tx, playerId) + 1 });
}

/** The player has the list of reports in front of them. */
export function markSeen(tx, playerId) {
    if (unseenOf(tx, playerId) === 0) return;
    tx.db.set(INBOX, playerId, { unseen: 0 });
    tell(tx, playerId, "seen");
}
