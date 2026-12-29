// Battles, one round per workflow step.
//
// openBattle() takes every unit off the planet into the battle document, so
// nothing else can use or change them while the rounds are fought.
// settleBattle() gives the survivors back. In between, fightNext() reads the
// state, fights one round with dice seeded by the round's number, and
// writes the state back: a step that runs twice changes nothing the second
// time.
import {
    countUnits,
    debrisOf,
    fightRound,
    isOver,
    LOOT_SHARE,
    repaired,
    side,
    winner,
} from "../rules/combat.js";
import { cargoSpace } from "../rules/fleet.js";
import { randomFrom } from "../rules/random.js";
import { add, fill, resources, scale, subtract, total } from "../rules/resources.js";
import { tell } from "./live.js";
import { endMission, join, turnBack } from "./missions.js";
import { placeOf, planetNow, savePlanet } from "./planets.js";
import { playerNow } from "./players.js";
import { report } from "./reports.js";
import { BATTLES, DEBRIS, MISSIONS, read } from "./store.js";

const standing = (battle, now, universe) => ({
    round: battle.state.round,
    over: isOver(battle.state),
    nextRoundAt: now + universe.roundMs,
});

/** Starts the battle, or returns where it stands when it has begun already. */
export function openBattle(tx, { missionId, mission, current }) {
    const begun = read(tx, BATTLES, missionId);
    if (begun) return { round: begun.state.round, over: isOver(begun.state), nextRoundAt: 0 };
    const { planet, events } = current;
    const attacker = playerNow(tx, mission.ownerId, mission.arrivesAt);
    const defender = playerNow(tx, planet.ownerId, mission.arrivesAt);
    const battle = {
        planetId: mission.to,
        place: placeOf(planet),
        attackerId: mission.ownerId,
        attackerName: mission.ownerName,
        defenderId: planet.ownerId,
        defenderName: planet.ownerName,
        startedAt: mission.arrivesAt,
        endedAt: 0,
        start: { attacker: mission.units, defender: planet.units },
        state: {
            round: 0,
            attacker: side(mission.units, attacker?.research),
            defender: side(planet.units, defender?.research),
        },
        rounds: [],
        result: null,
    };
    tx.db.create(BATTLES, missionId, battle);
    savePlanet(tx, mission.to, { ...planet, units: {}, battle: missionId }, events);
    return { round: 0, over: isOver(battle.state), nextRoundAt: 0 };
}

/** Fights the round after `round`; `narrate` turns its report into HTML for both players. */
export function fightNext(tx, { missionId, round, universe, now, narrate }) {
    const battle = read(tx, BATTLES, missionId);
    if (battle.state.round > round || isOver(battle.state)) return standing(battle, now, universe);
    const fought = fightRound(battle.state, randomFrom(`${missionId}:${round + 1}`));
    const next = {
        ...battle,
        state: fought.state,
        rounds: [...battle.rounds, fought.report],
    };
    tx.db.set(BATTLES, missionId, next);
    const text = narrate(next, fought.report);
    tell(tx, battle.attackerId, "toast", text);
    tell(tx, battle.defenderId, "toast", text);
    return standing(next, now, universe);
}

const lossOf = (before, after) =>
    Object.fromEntries(
        Object.entries(before)
            .map(([id, count]) => [id, count - (after[id] ?? 0)])
            .filter(([, count]) => count > 0),
    );

/** Ends the battle: repairs, debris, loot, and the survivors' way home. */
export function settleBattle(tx, { missionId, universe, now }) {
    const battle = read(tx, BATTLES, missionId);
    const mission = read(tx, MISSIONS, missionId);
    if (battle.result) return { missionId, returnsAt: mission?.returnsAt ?? null };

    const { attacker, defender } = battle.state;
    const lost = {
        attacker: lossOf(battle.start.attacker, attacker.units),
        defender: lossOf(battle.start.defender, defender.units),
    };
    const back = repaired(lost.defender, randomFrom(`${missionId}:repair`));
    const debris = debrisOf(lost.attacker, lost.defender);
    const outcome = winner(battle.state);

    const { planet, events } = planetNow(tx, battle.planetId, universe, now);
    let loot = resources();
    if (outcome === "attacker") {
        const research = attacker.research;
        const free = cargoSpace(attacker.units, research) - total(mission.cargo);
        loot = fill(scale(planet.resources, LOOT_SHARE), Math.max(0, free));
    }
    savePlanet(
        tx,
        battle.planetId,
        {
            ...planet,
            // Units the shipyard delivered during the battle are there already.
            units: join(planet.units, defender.units, back),
            resources: subtract(planet.resources, loot),
            battle: null,
        },
        events,
    );
    if (total(debris) > 0) {
        const field = read(tx, DEBRIS, battle.planetId);
        tx.db.set(DEBRIS, battle.planetId, {
            ...add(field ?? resources(), debris),
            updatedAt: now,
        });
    }
    const result = { winner: outcome, lost, repaired: back, debris, loot };
    tx.db.set(BATTLES, missionId, { ...battle, result, endedAt: now });

    const survivors = { ...mission, units: attacker.units, cargo: add(mission.cargo, loot) };
    const { returnsAt } =
        countUnits(attacker.units) > 0
            ? turnBack(tx, missionId, survivors, now)
            : endMission(tx, missionId, survivors);
    return { missionId, returnsAt };
}

/** The report of a battle for one side of it. */
export function reportBattle(tx, { missionId, side: who }) {
    const battle = read(tx, BATTLES, missionId);
    const { result, place, attackerName } = battle;
    const won = result.winner === who;
    const outcome = result.winner === "draw" ? "a draw" : won ? "victory" : "defeat";
    const title =
        who === "attacker"
            ? `Attack on ${place}: ${outcome}`
            : `${attackerName} attacked ${place}: ${outcome}`;
    report(tx, `${missionId}-${who}`, battle[`${who}Id`], {
        kind: "battle",
        title,
        at: battle.endedAt,
        battleId: missionId,
        ...result,
    });
}
