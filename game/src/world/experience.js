// What commanders learn: experience, and the word that they reached a level.
import { levelOf } from "../rules/level.js";
import { spentOnLevels } from "../rules/score.js";
import { tell } from "./live.js";
import { report } from "./reports.js";
import { PIRATES, PLANETS, PLAYERS, read } from "./store.js";

/** What a player from before there were levels has built and researched. */
function earlier(tx, { planets, research }) {
    return planets.reduce(
        (sum, id) => sum + spentOnLevels(read(tx, PLANETS, id)?.buildings),
        spentOnLevels(research),
    );
}

/** Gives such a player the experience for it; others keep what they have. */
export function catchUp(tx, id) {
    const player = read(tx, PLAYERS, id);
    if (!player || id === PIRATES || (player.experience ?? null) !== null) return;
    tx.db.update(PLAYERS, id, { experience: earlier(tx, player) });
}

/**
 * Adds to a player's experience. Call it where the thing it is for happens
 * once, in the same transaction, and before that is saved.
 */
export function learn(tx, id, amount, at) {
    if (!(amount > 0) || !id || id === PIRATES) return;
    catchUp(tx, id);
    const player = read(tx, PLAYERS, id);
    if (!player) return;
    const experience = player.experience + Math.floor(amount);
    tx.db.update(PLAYERS, id, { experience });
    tell(tx, id, "planet");
    const level = levelOf(experience);
    if (level === levelOf(player.experience)) return;
    report(tx, `${id}-level-${level}`, id, {
        kind: "level",
        title: `You are a commander of level ${level} now`,
        at,
    });
}
