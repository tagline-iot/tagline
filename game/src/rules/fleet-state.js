// The states of a fleet, and the only ways from one to the next:
//
//   outbound   flies to its target        -> fighting, holding, returning, gone
//   fighting   is in a battle it began    -> returning, gone
//   holding    guards the planet of an ally, and fights there: then `battle`
//              names the battle           -> returning, gone
//   returning  flies home                 -> gone
//   gone       landed, stationed or destroyed; its document is deleted
//
// This says what may follow. What happens then, to ships, planets and reports,
// is in world/missions.js and world/battles.js, which ask move() for every
// change. A mission holds its state in `status`.
import { createMachine } from "tagline:redux";

const notInBattle = (mission) => !mission.battle;
const onItsWay = (mission, { now }) => mission.type !== "trade" && mission.arrivesAt > now;

const fleet = createMachine({
    initial: "outbound",
    states: {
        outbound: {
            on: {
                fight: "fighting",
                hold: "holding",
                recall: { target: "returning", guard: onItsWay },
                turnBack: "returning",
                end: "gone",
            },
        },
        fighting: {
            on: {
                turnBack: "returning",
                end: "gone",
            },
        },
        holding: {
            on: {
                recall: { target: "returning", guard: notInBattle },
                turnBack: { target: "returning", guard: notInBattle },
                end: "gone",
            },
        },
        returning: {
            on: { end: "gone" },
        },
        gone: { final: true },
    },
});

const MOVES = new Set(["fight", "hold", "recall", "turnBack", "end"]);

// The machine keeps { value, context }; the guards see the mission as it is.
const stateOf = (mission) => ({ value: mission.status, context: mission });

/** How every fleet begins. */
export const DEPARTED = fleet.getInitialState().value;

/** Whether `mission` can make the move `type` at `now`. */
export const canMove = (mission, type, now) => fleet.can(stateOf(mission), { type, now });

/** `mission` after the move `type`. Throws a ReduxError if its state does not allow that. */
export function move(mission, type, now) {
    // The machine lets actions pass that it has never heard of.
    if (!MOVES.has(type)) throw new TypeError(`a fleet has no move ${type}`);
    return { ...mission, status: fleet(stateOf(mission), { type, now }).value };
}
