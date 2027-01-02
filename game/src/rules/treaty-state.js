// The states of a treaty, a defense pact or peace, as one of the two sides sees
// it, and what that side can do:
//
//   none      nothing was offered           sign -> offered
//   offered   I have signed, they have not  end  -> none      (taken back)
//   asked     they have signed, I have not  sign -> active
//                                           end  -> none      (declined)
//   active    both have signed              end  -> none      (it is over)
//
// Each side holds the treaty as { name, status, at }, or nothing for "none". The
// other side sees the same treaty from its end: MIRROR. What a treaty brings is
// in friends.js, and who is told in world/diplomacy.js.
import { createMachine } from "tagline:redux";

const treaty = createMachine({
    initial: "none",
    states: {
        none: { on: { sign: "offered" } },
        offered: { on: { end: "none" } },
        asked: { on: { sign: "active", end: "none" } },
        active: { on: { end: "none" } },
    },
});

const MIRROR = { none: "none", offered: "asked", asked: "offered", active: "active" };
const MOVES = new Set(["sign", "end"]);

const stateOf = (entry) => ({ value: entry?.status ?? "none", context: {} });

/** Whether the side that holds `entry`, or nothing, can "sign" or "end" it. */
export const canDo = (entry, type) => treaty.can(stateOf(entry), { type });

/** Whether the other side waits for an answer. */
export const isAsked = (entry) => Boolean(entry) && canDo(entry, "sign");

/**
 * The states of both sides, `{ mine, theirs }`, after the side that holds
 * `entry` has done `type`. Throws a ReduxError if its state does not allow that.
 */
export function after(entry, type) {
    // The machine lets actions pass that it has never heard of.
    if (!MOVES.has(type)) throw new TypeError(`a treaty has no move ${type}`);
    const mine = treaty(stateOf(entry), { type }).value;
    return { mine, theirs: MIRROR[mine] };
}
