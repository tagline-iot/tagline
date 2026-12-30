// What people hear when a fleet sets out against them or their allies.
import { AllyToast, AttackToast } from "../views/toasts.js";
import { alliesOf } from "./diplomacy.js";
import { tell } from "./live.js";
import { playerNow } from "./players.js";
import { PIRATES } from "./store.js";

export function raiseAlarm(tx, mission, now) {
    const { type, targetOwnerId } = mission;
    if ((type !== "attack" && type !== "conquer") || targetOwnerId === PIRATES) return;
    tell(tx, targetOwnerId, "toast", String(AttackToast(mission)));
    const target = playerNow(tx, targetOwnerId, now);
    const text = String(AllyToast(mission, target.name));
    for (const id of alliesOf(tx, target)) if (id !== mission.ownerId) tell(tx, id, "toast", text);
}
