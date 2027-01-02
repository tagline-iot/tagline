// Who is at war: nobody declares one, an attack begins it. Both sides hold it,
//
//   player.wars = { <player id>: { name, at, by } }   the last attack, and whose it was
//
// and it is over when no attack has followed for a while (rules/friends.js) or
// when they sign a treaty.
import { isAtWar } from "../rules/friends.js";
import { tell } from "./live.js";
import { report } from "./reports.js";
import { PLAYERS } from "./store.js";

/** `attacker` sends a fleet against `target`. */
export function wage(tx, { attacker, target, now }) {
    const known = isAtWar(attacker, target.id, now);
    for (const [one, other] of [
        [attacker, target],
        [target, attacker],
    ]) {
        const war = { name: other.name, at: now, by: attacker.id };
        tx.db.update(PLAYERS, one.id, { wars: { [other.id]: war } });
        tell(tx, one.id, "diplomacy");
    }
    if (known) return;
    report(tx, `${attacker.id}-${target.id}-war-${now}`, target.id, {
        kind: "war",
        title: `${attacker.name} attacks you: you are at war`,
        at: now,
    });
}

/** What ends a war between `id` and the player it is written to. */
export const noWar = (id) => ({ wars: { [id]: null } });
