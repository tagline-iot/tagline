// What fleets can be sent for. What each mission does is in world/missions/.
export const MISSION_TYPES = {
    attack: "Attack",
    transport: "Transport",
    deploy: "Deploy",
    defend: "Defend",
    spy: "Espionage",
    colonize: "Colonize",
    conquer: "Conquer",
    recycle: "Recycle",
};

/** With those nobody can order. */
export const MISSION_NAMES = { ...MISSION_TYPES, trade: "Trade convoy" };

const HOSTILE = new Set(["attack", "conquer", "spy"]);

const FRIENDLY = new Set(["transport", "defend", "trade"]);

export const isHostile = ({ type }) => HOSTILE.has(type);

/** Whether the owner of the target sees the fleet come, in war or in peace. */
export const isSeen = ({ type }) => HOSTILE.has(type) || FRIENDLY.has(type);
