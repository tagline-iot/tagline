// What people hear when a fleet sets out against them or their allies, and
// when a computer player notices it.
import { noticesAt, skillOf } from "../rules/habits.js";
import { randomFrom } from "../rules/random.js";
import { AllyToast, AttackToast } from "../views/toasts.js";
import { alliesOf } from "./diplomacy.js";
import { tell } from "./live.js";
import { playerNow } from "./players.js";
import { BOTS, PIRATES, read } from "./store.js";

export function raiseAlarm(tx, mission, now) {
    const { type, targetOwnerId } = mission;
    if ((type !== "attack" && type !== "conquer") || targetOwnerId === PIRATES) return;
    tell(tx, targetOwnerId, "toast", String(AttackToast(mission)));
    warnBot(tx, mission);
    const target = playerNow(tx, targetOwnerId, now);
    const text = String(AllyToast(mission, target.name));
    for (const id of alliesOf(tx, target)) if (id !== mission.ownerId) tell(tx, id, "toast", text);
}

/** Sets the time at which a bot will look up (world/bots/turn.js). */
function warnBot(tx, mission) {
    const { targetOwnerId: id, run } = mission;
    const bot = read(tx, BOTS, id);
    if (!bot?.playing) return;
    const at = noticesAt(mission, skillOf(id, bot), randomFrom(run));
    if (at === 0) return;
    tx.db.update(BOTS, id, { alarmAt: bot.alarmAt > 0 ? Math.min(bot.alarmAt, at) : at });
}
