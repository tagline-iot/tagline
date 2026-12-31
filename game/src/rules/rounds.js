// A round of the game: it opens at a set time, and ends when somebody
// finishes a star gate. The gate can stand on colonies only, because those
// can be conquered: rivals can take it before it is finished.
export const GATE = "star_gate";

/**
 * Where a round stands `now`:
 *   preparing  the world of the round before is being cleared
 *   early      open for signing up, but nothing can be ordered yet
 *   running
 *   over       somebody has won
 */
export function phaseOf({ preparing, opensAt = 0, endedAt = 0 }, now) {
    if (preparing) return "preparing";
    if (endedAt > 0) return "over";
    return opensAt > now ? "early" : "running";
}

/** Why level `level` of the gate cannot be built on the planet, or null. */
export function gateProblem(planet, level, { gateLevels }) {
    if (planet.home) return "A star gate can only be built on a colony.";
    return level > gateLevels ? "The star gate has every level." : null;
}

/** The gates as `[{ planetId, level, ownerId, ownerName }]`, the furthest first. */
export const gatesOf = ({ gates = {} }) =>
    Object.entries(gates)
        .map(([planetId, gate]) => ({ planetId, ...gate }))
        .sort((a, b) => b.level - a.level || a.planetId.localeCompare(b.planetId));
