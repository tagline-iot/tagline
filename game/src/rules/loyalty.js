// Loyalty: how firmly a planet stands by its owner, from 0 to 100. A won
// battle with a governor ship lowers it; it recovers with time, and at 0 the
// planet changes hands. The idea is Travian's; the numbers are this game's.
//
//   planet.loyalty = { value, at }   absent on a planet nobody has shaken
//
// Like stores, it is not updated every second: loyaltyAt() works it out.
import { HOUR_MS } from "./economy.js";
import { between } from "./random.js";

export const FULL_LOYALTY = 100;
/** What a planet holds of loyalty to the commander who has just conquered it. */
export const NEW_LOYALTY = 50;
/** Points regained an hour, in a universe of speed 1. */
export const RECOVERY = 2;

// One battle costs this much, however many governors took part, so that no
// planet falls in a single attack.
const LEAST = 20;
const MOST = 30;

// It races the fleets that lower it, so it goes at their speed.
export const recovery = ({ fleetSpeed = 1 } = {}) => RECOVERY * fleetSpeed;

/** The planet's loyalty `now`. A homeworld never wavers. */
export function loyaltyAt({ home, loyalty }, universe, now) {
    if (home || !loyalty) return FULL_LOYALTY;
    const hours = Math.max(0, now - loyalty.at) / HOUR_MS;
    return Math.min(FULL_LOYALTY, loyalty.value + hours * recovery(universe));
}

/** `{ from, to }`: what one won battle makes of it, in whole points. */
export function shaken(loyalty, random) {
    const from = Math.floor(loyalty);
    return { from, to: Math.max(0, from - between(random, LEAST, MOST)) };
}

/** The fewest won battles that can bring `loyalty` to 0. */
export const winsNeeded = (loyalty) => Math.max(1, Math.ceil(Math.floor(loyalty) / MOST));
