// Conquest: what a won battle with a governor ship does to a planet, and how
// a planet changes hands.
import { planetLimit } from "../rules/galaxy.js";
import { loyaltyAt, NEW_LOYALTY, shaken } from "../rules/loyalty.js";
import { randomFrom } from "../rules/random.js";
import { add } from "../rules/resources.js";
import { join, without } from "../rules/units.js";
import { tell } from "./live.js";
import { chart } from "./map.js";
import { playerNow, updatePlayer } from "./players.js";
import { noteGate } from "./rounds.js";
import { MISSIONS, PIRATES, PLAYERS, read } from "./store.js";

/**
 * What a won battle does to the planet's loyalty: `{ from, to, conquered,
 * full }`, or null if it leaves it alone. `full`: it would have fallen, but
 * the winner may hold no more planets.
 */
export function shake(tx, { missionId, mission, planet, survivors, universe, now }) {
    if (mission.type !== "conquer" || !survivors.governor_ship || planet.home) return null;
    const { from, to } = shaken(
        loyaltyAt(planet, universe, now),
        randomFrom(`${missionId}:loyalty`),
    );
    const { planets, research } = playerNow(tx, mission.ownerId, now);
    const full = planets.length >= planetLimit(research);
    return { from, to, conquered: to === 0 && !full, full: to === 0 && full };
}

/**
 * Gives the planet to the owner of `mission`, whose fleet stays there; one
 * governor ship becomes its government. Returns the planet, not saved.
 *
 * Buildings, stores and units go with the planet. What was being built is
 * lost: the queues are emptied, and their workflow runs, no longer named by
 * the planet, end at their next step.
 */
export function handOver(tx, { mission, planet, survivors, now }) {
    const id = mission.to;
    const loser = planet.ownerId;
    if (loser !== PIRATES) {
        const { planets } = read(tx, PLAYERS, loser);
        // Without an event: the loser's open pages of this planet must first
        // find the report, which reportBattle() writes and tells them about.
        tx.db.update(PLAYERS, loser, { planets: planets.filter((other) => other !== id) });
    }
    const winner = playerNow(tx, mission.ownerId, now);
    updatePlayer(tx, winner.id, { planets: [...winner.planets, id] });

    // Fleets on their way here now concern the new owner.
    const { docs } = tx.db.query(MISSIONS, { where: [["to", "==", id]], limit: 100 });
    for (const { id: other, data } of docs)
        if (data.status === "outbound") tx.db.update(MISSIONS, other, { targetOwnerId: winner.id });
    tell(tx, winner.id, "fleet");
    tell(tx, loser, "fleet");

    const taken = {
        ...planet,
        ownerId: winner.id,
        ownerName: winner.name,
        ownerFace: winner.face,
        captain: null,
        loyalty: { value: NEW_LOYALTY, at: now },
        units: join(planet.units, without(survivors, { governor_ship: 1 })),
        resources: add(planet.resources, mission.cargo),
        queue: [],
        yard: [],
        runs: {},
        garrison: null,
    };
    chart(tx, id, taken);
    noteGate(tx, id, taken, now);
    return taken;
}
