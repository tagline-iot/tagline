// The rounds of the game: when one opens, who builds a star gate, who has won.
//
//   game_rounds/current    { number, opensAt, gates, endedAt, winner, preparing }
//                          gates by planet id: { level, ownerId, ownerName }
//   game_rounds/<number>   the hall of fame: how a round ended
//
// Nothing ends by itself but the round: the world stays as it was, for
// everyone to look at, until the administrator starts the next one
// (tasks/round.js).
import { GATE, phaseOf } from "../rules/rounds.js";
import { tell } from "./live.js";
import { report } from "./reports.js";
import { PLAYERS, read, refuse, ROUNDS, universeOf } from "./store.js";

const CURRENT = "current";
const TOP = 10;

export const FIRST = {
    number: 1,
    opensAt: 0,
    gates: {},
    endedAt: 0,
    winner: null,
    preparing: false,
};

/** The round; worlds from before there were rounds are in their first. */
export const roundOf = (tx) => ({ ...FIRST, ...read(tx, ROUNDS, CURRENT) });

export const saveRound = (tx, round) => tx.db.set(ROUNDS, CURRENT, round);

/** Refuses what can only be done while the round runs. */
export function mustRun(tx, now) {
    const phase = phaseOf(roundOf(tx), now);
    if (phase === "early") refuse("The round has not opened yet.");
    if (phase === "preparing") refuse("The next round is being prepared.");
    if (phase === "over") refuse("The round is over.");
}

/**
 * Notes the gate on a planet after it has grown or changed hands `at`; one
 * with every level ends the round.
 */
export function noteGate(tx, id, planet, at) {
    const level = planet.buildings[GATE] ?? 0;
    const round = roundOf(tx);
    if (level === 0 || round.endedAt || round.preparing) return;
    const { ownerId, ownerName, ownerFace = null } = planet;
    const next = { ...round, gates: { ...round.gates, [id]: { level, ownerId, ownerName } } };
    if (level >= universeOf(tx).gateLevels) {
        const alliance = read(tx, PLAYERS, ownerId)?.alliance ?? null;
        next.endedAt = at;
        next.winner = { id: ownerId, name: ownerName, face: ownerFace, alliance, planetId: id };
    }
    saveRound(tx, next);
    tell(tx, ownerId, "planet");
}

/** Whether the ended round still has to be written into the hall of fame. */
export const isRecorded = (tx, { number }) => read(tx, ROUNDS, String(number)) !== null;

/**
 * Writes a round into the hall of fame, once, and tells the commanders of the
 * ranking who has won. `players` is the final ranking; `alliance` the
 * winner's, or null. A round that was given up has no winner.
 */
export function recordRound(tx, { round, players, alliance, now }) {
    if (isRecorded(tx, round)) return;
    const { number, opensAt, winner } = round;
    const endedAt = round.endedAt || now;
    const members = alliance ? Object.values(alliance.members).map(({ name }) => name) : [];
    tx.db.create(ROUNDS, String(number), {
        number,
        opensAt,
        endedAt,
        winner: winner && {
            ...winner,
            alliance: alliance && { tag: alliance.tag, name: alliance.name, members },
        },
        commanders: players.length,
        players: players.slice(0, TOP).map(({ id, name, face, total }) => ({
            id,
            name,
            face,
            total,
        })),
    });
    if (!winner) return;
    const title = `Round ${number} is over: ${winner.name} has finished the star gate`;
    for (const { id } of players.slice(0, 100))
        report(tx, `${id}-round-${number}`, id, { kind: "round", title, at: endedAt });
}
