// What commanders read when a fleet has arrived.
import { report } from "../reports.js";

// What a standing order does every few minutes is no news to who gave it.
const ROUTINE = new Set(["transport", "deploy", "recycle"]);

export const tellBoth = ({ tx, missionId, mission, at, current }, title, details) => {
    const base = { kind: mission.type, at, ...details };
    if (!(mission.standing && ROUTINE.has(mission.type)))
        report(tx, `${missionId}-arrived`, mission.ownerId, { ...base, title });
    const other = current?.planet.ownerId;
    if (other && other !== mission.ownerId)
        report(tx, `${missionId}-visited`, other, { ...base, title });
};
