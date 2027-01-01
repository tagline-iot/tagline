// Espionage: what probes find out, and how many of them are shot down first.
// The idea of counter-espionage is OGame's; the numbers are this game's.
import { objectOf } from "./objects.js";

// So many armed units shoot down every probe of a spy of their own level,
// were it not for MOST.
const GUNS = 400;
// As much as a light fighter: the guns of cargo ships hit no probe.
const ARMED = 50;
/** However strong a planet is, some probes of a large swarm get through. */
const MOST = 0.9;

/** How good a commander is at it, as a spy and against spies. */
export const spyLevel = (player) =>
    (player?.research?.espionage_technology ?? 0) + (player?.traits?.spying ?? 0);

const armed = (units) =>
    Object.entries(units).reduce(
        (sum, [id, count]) => sum + (objectOf(id).attack >= ARMED ? count : 0),
        0,
    );

/**
 * The share of probes that `units` shoot down. `lead` is how many levels their
 * commander is above the spy: each doubles the share, each below halves it.
 */
export const shotDown = (units, lead = 0) => Math.min(MOST, (armed(units) / GUNS) * 2 ** lead);

/** How many of `probes` are lost: that share, its fraction up to the dice. */
export const probesLost = (probes, share, random) =>
    Math.min(probes, Math.floor(probes * share + random()));

/** What `probes` that got through see besides the stores. */
export function insight(probes, lead) {
    const sight = probes - lead;
    return { units: sight >= 2, buildings: sight >= 4, research: sight >= 6 };
}
