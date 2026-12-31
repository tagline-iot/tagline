// Beginner's protection: for a while after signing up, nobody can attack,
// conquer or spy on a commander. It ends early when they attack another
// commander; pirates do not count.
const HOUR = 3_600_000;
// However fast the universe runs, a person needs some time to look around.
const SHORTEST = HOUR / 4;

/** How long a new commander is protected, in ms. */
export const protectionMs = ({ protectionHours, economySpeed }) =>
    protectionHours > 0 ? Math.max(SHORTEST, (protectionHours * HOUR) / economySpeed) : 0;

/** Players from before there was protection have none. */
export const isProtected = (player, now) => (player?.protectedUntil ?? 0) > now;
