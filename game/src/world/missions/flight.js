// Fleets in the air. A mission is a document while its ships fly and is
// deleted when they land; the game-mission workflow moves it along.
//
//   mission = { type, ownerId, ownerName, from, to, targetOwnerId, units,
//               cargo, status, departedAt, flightMs, arrivesAt, returnsAt, run }
//   standing is the id of the standing order that sent it, if one did
//   status is its state: rules/fleet-state.js draws them all, and every change goes
//             through its move()
//
// A fleet that holds stays at an ally's planet until it is called back, and
// fights there: `battle` names the one it is in (world/battles.js).
// A convoy of the market (type "trade") has no ships and ends where it arrives.
//
// Units and cargo leave the planet in the transaction that starts the
// workflow, and come back in the one that deletes the mission, so ships are
// always in exactly one place.
import { randomUUID } from "tagline:crypto";
import { start } from "tagline:workflow";
import { move } from "../../rules/fleet-state.js";
import { isSeen } from "../../rules/missions.js";
import { add } from "../../rules/resources.js";
import { join } from "../../rules/units.js";
import { tell } from "../live.js";
import { placeOf, planetNow, savePlanet } from "../planets.js";
import { updatePlayer } from "../players.js";
import { report } from "../reports.js";
import { MISSIONS, PLAYERS, read } from "../store.js";

export function saveMission(tx, id, mission) {
    tx.db.set(MISSIONS, id, { ...mission, dueAt: nextStop(mission) });
    tell(tx, mission.ownerId, "fleet");
    if (isSeen(mission)) tell(tx, mission.targetOwnerId, "fleet");
}

/** When the repair job should worry; 0 for a fleet that waits for its owner. */
function nextStop({ status, arrivesAt, returnsAt }) {
    if (status === "holding") return 0;
    return status === "outbound" ? arrivesAt : (returnsAt ?? arrivesAt);
}

/** What the workflow goes on with: where the mission stands. */
export const standing = (missionId, mission) => ({
    missionId,
    status: mission?.status ?? "gone",
    returnsAt: mission?.returnsAt ?? null,
});

/** A fleet that is "returning" lands at `returnsAt`, in a workflow run of its own. */
export function flyHome(tx, missionId, mission, returnsAt) {
    const run = randomUUID();
    saveMission(tx, missionId, { ...mission, returnsAt, run });
    start("game-return", { missionId, returnsAt }, { runId: run });
}

/** Turns a fleet around; it lands `flightMs` after `from`. */
export function turnBack(tx, missionId, mission, from) {
    const next = { ...move(mission, "turnBack"), returnsAt: from + mission.flightMs };
    saveMission(tx, missionId, next);
    return standing(missionId, next);
}

/** The fleet is gone: destroyed, or merged into a planet. */
export function endMission(tx, missionId, mission) {
    const { status } = move(mission, "end");
    tx.db.delete(MISSIONS, missionId);
    if (mission.type !== "trade") {
        const { fleets } = read(tx, PLAYERS, mission.ownerId);
        updatePlayer(tx, mission.ownerId, { fleets: Math.max(0, fleets - 1) });
    }
    tell(tx, mission.ownerId, "fleet");
    if (isSeen(mission)) tell(tx, mission.targetOwnerId, "fleet");
    return standing(missionId, { status });
}

/** Adds a fleet's units and cargo to a planet. */
export function unload(tx, id, { planet, events }, mission) {
    savePlanet(
        tx,
        id,
        {
            ...planet,
            units: join(planet.units, mission.units),
            resources: add(planet.resources, mission.cargo),
        },
        events,
    );
}

/** The fleet is home again. Running it a second time finds no mission. */
export function land(tx, { missionId, run, universe }) {
    const mission = read(tx, MISSIONS, missionId);
    if (!mission || mission.run !== run || mission.status !== "returning") return null;
    let { from, fromName } = mission;
    let home = planetNow(tx, from, universe, mission.returnsAt);
    if (home?.planet.ownerId !== mission.ownerId) {
        // Conquered while the fleet was away. A homeworld never is.
        from = read(tx, PLAYERS, mission.ownerId).home;
        home = planetNow(tx, from, universe, mission.returnsAt);
        fromName = `${placeOf(home.planet)}; ${fromName} is lost`;
    }
    unload(tx, from, home, mission);
    if (!mission.standing || from !== mission.from)
        report(tx, `${missionId}-landed`, mission.ownerId, {
            kind: "landed",
            title: `Your fleet is back at ${fromName}`,
            at: mission.returnsAt,
            units: mission.units,
            cargo: mission.cargo,
        });
    endMission(tx, missionId, mission);
    return null;
}

/** Hands a mission that is overdue to a new run. */
export function repairMission(tx, { id }) {
    const mission = read(tx, MISSIONS, id);
    if (!mission) return;
    if (mission.status === "returning") return flyHome(tx, id, mission, mission.returnsAt);
    const run = randomUUID();
    saveMission(tx, id, { ...mission, run });
    start("game-mission", { missionId: id, arrivesAt: mission.arrivesAt }, { runId: run });
}
