// Battles, one round per workflow step.
//
// openBattle() takes every unit off the planet into the battle document, so
// nothing else can use or change them while the rounds are fought.
// settleBattle() gives the survivors back. In between, fightNext() reads the
// state, fights one round with dice seeded by the round's number, and
// writes the state back: a step that runs twice changes nothing the second
// time.
//
// Fleets of allies that hold at the planet fight on its side, as one force with
// its owner's research. The survivors are shared out by what each has sent.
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
import { shareOut } from "../rules/friends.js";
import { CAPTAINS } from "../rules/people.js";
import { randomFrom } from "../rules/random.js";
import { add, fill, resources, scale, subtract, total } from "../rules/resources.js";
import { spentOnUnits } from "../rules/score.js";
import { join, without } from "../rules/units.js";
import { handOver, shake } from "./conquest.js";
import { learn } from "./experience.js";
import { tell, tellWorld } from "./live.js";
import { endMission, saveMission, turnBack } from "./missions/flight.js";
import { guestsAt, partIfStrangers } from "./missions/guests.js";
import { placeOf, planetNow, savePlanet, traitsAt } from "./planets.js";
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
    const guests = guestsAt(tx, mission.to);
    const units = join(planet.units, ...guests.map(({ data }) => data.units));
    const battle = {
        planetId: mission.to,
        place: placeOf(planet),
        attackerId: mission.ownerId,
        attackerName: mission.ownerName,
        attackerFace: attacker?.face ?? null,
        defenderId: planet.ownerId,
        defenderName: planet.ownerName,
        defenderFace: planet.ownerFace ?? null,
        // What a pirate captain has to say about it.
        words: CAPTAINS[planet.captain]?.words ?? null,
        guests: guests.map(({ id, data }) => ({
            missionId: id,
            ownerId: data.ownerId,
            name: data.ownerName,
            units: data.units,
        })),
        startedAt: mission.arrivesAt,
        endedAt: 0,
        start: { attacker: mission.units, defender: units },
        state: {
            round: 0,
            attacker: side(mission.units, attacker?.research, attacker?.traits),
            defender: side(units, defender?.research, traitsAt(planet, defender)),
        },
        rounds: [],
        result: null,
    };
    tx.db.create(BATTLES, missionId, battle);
    savePlanet(tx, mission.to, { ...planet, units: {}, battle: missionId }, events);
    for (const { id, data } of guests) saveMission(tx, id, { ...data, battle: missionId });
    return { round: 0, over: isOver(battle.state), nextRoundAt: 0 };
}

/** Fights the round after `round`; `show` makes its HTML for both players (views/pushed.js). */
export function fightNext(tx, { missionId, round, universe, now, show }) {
    const battle = read(tx, BATTLES, missionId);
    // A new round of the game has begun, and this world is gone.
    if (!battle) return { round, over: true, nextRoundAt: 0 };
    if (battle.state.round > round || isOver(battle.state)) return standing(battle, now, universe);
    const fought = fightRound(battle.state, randomFrom(`${missionId}:${round + 1}`));
    const next = {
        ...battle,
        state: fought.state,
        rounds: [...battle.rounds, fought.report],
    };
    tx.db.set(BATTLES, missionId, next);
    const text = show.round(next, fought.report);
    tell(tx, battle.attackerId, "toast", text);
    tell(tx, battle.defenderId, "toast", text);
    for (const id of new Set(battle.guests?.map(({ ownerId }) => ownerId)))
        tell(tx, id, "toast", text);
    return standing(next, now, universe);
}

const lossOf = (before, after) =>
    Object.fromEntries(
        Object.entries(before)
            .map(([id, count]) => [id, count - (after[id] ?? 0)])
            .filter(([, count]) => count > 0),
    );

/**
 * Ends the battle: repairs, debris, loot, and the survivors' way home; or the
 * planet changes hands, and they stay.
 */
export function settleBattle(tx, { missionId, universe, now }) {
    const battle = read(tx, BATTLES, missionId);
    const mission = read(tx, MISSIONS, missionId);
    if (!battle || (!mission && !battle.result)) return { missionId, returnsAt: null };
    if (battle.result) return { missionId, returnsAt: mission?.returnsAt ?? null };

    const { attacker, defender } = battle.state;
    const lost = {
        attacker: lossOf(battle.start.attacker, attacker.units),
        defender: lossOf(battle.start.defender, defender.units),
    };
    const back = repaired(lost.defender, randomFrom(`${missionId}:repair`));
    const debris = debrisOf(lost.attacker, lost.defender);
    const outcome = winner(battle.state);

    const guests = battle.guests ?? [];
    const sent = guests.map(({ units }) => units);
    // The planet's own share is what the guests have not sent.
    const own = without(battle.start.defender, join(...sent));
    const [kept, ...left] = shareOut(defender.units, [own, ...sent]);

    const { planet, events } = planetNow(tx, battle.planetId, universe, now);
    const survivors = attacker.units;
    const loyalty =
        outcome === "attacker"
            ? shake(tx, { missionId, mission, planet, survivors, universe, now })
            : null;
    const conquered = loyalty?.conquered ?? false;
    let loot = resources();
    if (outcome === "attacker" && !conquered) {
        const research = attacker.research;
        const free = cargoSpace(attacker.units, research, attacker.traits) - total(mission.cargo);
        loot = fill(scale(planet.resources, LOOT_SHARE), Math.max(0, free));
    }
    const after = {
        ...planet,
        // Units the shipyard delivered during the battle are there already.
        units: join(planet.units, kept, back),
        resources: subtract(planet.resources, loot),
        battle: null,
        ...(loyalty && { loyalty: { value: loyalty.to, at: now } }),
    };
    if (conquered)
        savePlanet(tx, battle.planetId, handOver(tx, { mission, planet: after, survivors, now }));
    else {
        savePlanet(tx, battle.planetId, after, events);
        // The galaxy shows how loyal a planet is.
        if (loyalty) tellWorld(tx, "map");
    }
    if (total(debris) > 0) {
        const field = read(tx, DEBRIS, battle.planetId);
        tx.db.set(DEBRIS, battle.planetId, {
            ...add(field ?? resources(), debris),
            updatedAt: now,
        });
    }
    const result = { winner: outcome, lost, repaired: back, debris, loot, loyalty };
    tx.db.set(BATTLES, missionId, { ...battle, result, endedAt: now });
    learn(tx, battle.attackerId, spentOnUnits(without(lost.defender, back)), now);
    // The defenders share by the worth of what each had there.
    const worth = spentOnUnits(battle.start.defender) || 1;
    const learnt = (units) => (spentOnUnits(lost.attacker) * spentOnUnits(units)) / worth;
    learn(tx, battle.defenderId, learnt(own), now);
    for (const { ownerId, units } of guests) learn(tx, ownerId, learnt(units), now);
    guests.forEach((guest, index) =>
        dismiss(tx, { missionId, battle, result, guest, units: left[index], now }),
    );

    const fleet = { ...mission, units: survivors, cargo: add(mission.cargo, loot) };
    const { returnsAt } =
        countUnits(survivors) > 0 && !conquered
            ? turnBack(tx, missionId, fleet, now)
            : endMission(tx, missionId, fleet);
    return { missionId, returnsAt };
}

/** After the battle a guest holds on with what is left, or is no more. */
function dismiss(tx, { missionId, battle, result, guest, units, now }) {
    const outcome = { attacker: "defeat", defender: "victory", draw: "a draw" }[result.winner];
    report(tx, `${missionId}-guest-${guest.missionId}`, guest.ownerId, {
        kind: "battle",
        title: `Your fleet defended ${battle.place}: ${outcome}`,
        at: now,
        battleId: missionId,
        ...result,
    });
    const mission = read(tx, MISSIONS, guest.missionId);
    if (!mission) return;
    const fleet = { ...mission, units, battle: null };
    if (countUnits(units) === 0) endMission(tx, guest.missionId, fleet);
    else if (!partIfStrangers(tx, guest.missionId, fleet, now))
        saveMission(tx, guest.missionId, fleet);
}

/** The report of a battle for one side of it. */
export function reportBattle(tx, { missionId, side: who }) {
    const battle = read(tx, BATTLES, missionId);
    if (!battle?.result) return;
    const { result, place, attackerName } = battle;
    const won = result.winner === who;
    const outcome = result.winner === "draw" ? "a draw" : won ? "victory" : "defeat";
    const conquered = result.loyalty?.conquered;
    const title =
        who === "attacker"
            ? conquered
                ? `You conquered ${place}`
                : result.loyalty
                  ? `${place} is shaken: its loyalty fell from ${result.loyalty.from} to ${result.loyalty.to}`
                  : `Attack on ${place}: ${outcome}`
            : conquered
              ? `${attackerName} conquered ${place}`
              : `${attackerName} attacked ${place}: ${outcome}`;
    report(tx, `${missionId}-${who}`, battle[`${who}Id`], {
        kind: "battle",
        title,
        at: battle.endedAt,
        battleId: missionId,
        ...result,
    });
    // Pages still open on the lost planet go to this report (app.js, onOwnPlanet).
    if (conquered && who === "defender") tell(tx, battle.defenderId, "planet");
}
