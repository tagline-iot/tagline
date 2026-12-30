// Who stands together: members of one alliance, and commanders with a defense
// pact. Also how those who fought side by side share what is left, and what a
// bargain on the market may look like.
import { RESOURCES } from "./resources.js";

export const isPact = (pact) => pact?.status === "active";

/** Whether two players (each with its `id`) are allies, one way or the other. */
export const areAllies = (one, other) =>
    Boolean(one.alliance && one.alliance === other.alliance) || isPact(one.pacts?.[other.id]);

/**
 * Splits `units`, the survivors of several groups that fought as one, among
 * them: each gets its share of every kind, and those with the largest rest get
 * the ones left over. Returns an array like `groups`.
 */
export function shareOut(units, groups) {
    const shares = groups.map(() => ({}));
    for (const [id, left] of Object.entries(units)) {
        const sent = groups.map((group) => group[id] ?? 0);
        const all = sent.reduce((sum, count) => sum + count, 0);
        const exact = sent.map((count) => (left * count) / all);
        const given = exact.map(Math.floor);
        let rest = left - given.reduce((sum, count) => sum + count, 0);
        const order = exact
            .map((share, index) => ({ index, over: share - given[index] }))
            .sort((a, b) => b.over - a.over || a.index - b.index);
        for (const { index } of order) {
            if (rest <= 0) break;
            given[index] += 1;
            rest -= 1;
        }
        given.forEach((count, index) => {
            if (count > 0) shares[index][id] = count;
        });
    }
    return shares;
}

// --- The market ------------------------------------------------------------------------

export const LEAST_OFFER = 100;
// One unit may not cost more than this many of another: a slip of the hand.
export const WORST_RATE = 10;

/** What is wrong with a bargain, as a sentence, or null. */
export function bargainProblem({ give, amount, want, price }) {
    if (!RESOURCES.includes(give) || !RESOURCES.includes(want)) return "Choose two resources.";
    if (give === want) return "Offer one resource for another.";
    for (const count of [amount, price])
        if (!Number.isSafeInteger(count) || count < LEAST_OFFER)
            return `The smallest amount is ${LEAST_OFFER}.`;
    if (amount > price * WORST_RATE || price > amount * WORST_RATE)
        return `One unit costs at most ${WORST_RATE} of another.`;
    return null;
}

/** What a resource is worth in metal, about: how rarely mines give it. */
export const WORTH = { metal: 1, crystal: 1.5, deuterium: 2.5 };

/** What the taker gets for each unit of worth paid: above 1 is a good deal. */
export const dealFor = ({ give, amount, want, price }) =>
    (amount * WORTH[give]) / (price * WORTH[want]);
