// Reports to players. The id is built from what the report is about, so a
// workflow step that runs twice writes the same report twice, not two.
// A document trigger (tasks/notify.js) tells the player about each new one.
import { PIRATES, REPORTS, read } from "./store.js";

export function report(tx, id, playerId, { kind, title, at, ...details }) {
    if (!playerId || playerId === PIRATES) return;
    if (read(tx, REPORTS, id)) return;
    tx.db.set(REPORTS, id, { playerId, kind, title, at, read: false, details });
}
