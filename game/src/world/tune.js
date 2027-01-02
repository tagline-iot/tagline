// The administrator changes the settings of a running universe.
import { parseCoordinate } from "../rules/fleet.js";
import { loyaltyAt } from "../rules/loyalty.js";
import { dueAt } from "../rules/planet.js";
import { gatesOf } from "../rules/rounds.js";
import { isWithin } from "../rules/settings.js";
import { botsPlaying, settleBots } from "./bots/roster.js";
import { tell } from "./live.js";
import { foundPirates, removePirates } from "./pirates.js";
import { planetNow, savePlanet } from "./planets.js";
import { onlinePeople } from "./presence.js";
import { roundOf } from "./rounds.js";
import { PIRATES, PLANETS, read, refuse, SETTINGS, universeOf } from "./store.js";

// An invocation publishes at most 64 events; the others see it a little later.
const TOLD = 30;

function everyPlanet(tx) {
    const found = [];
    let cursor;
    do {
        const page = tx.db.query(PLANETS, { limit: 100, cursor });
        for (const { id, data } of page.docs) found.push({ id, ownerId: data.ownerId });
        cursor = page.cursor;
    } while (cursor);
    return found;
}

/**
 * Stores and loyalty are worked out from the time a planet was saved, at the
 * speed of the moment. Before a speed changes, every planet is therefore saved
 * as it is now: the new speed must not change what was.
 */
function settleAccounts(tx, planets, universe, now) {
    for (const { id } of planets) {
        const { planet, events } = planetNow(tx, id, universe, now);
        const next = planet.loyalty
            ? { ...planet, loyalty: { value: loyaltyAt(planet, universe, now), at: now } }
            : planet;
        // savePlanet() tells the owner, which is too much for all at once.
        if (events.length > 0) savePlanet(tx, id, next, events);
        else tx.db.set(PLANETS, id, { ...next, dueAt: dueAt(next) });
    }
}

/** Takes over `values` of the form; returns whether the map has to be drawn anew. */
export function tune(tx, { bots, ...values }, { now, show }) {
    const before = universeOf(tx);
    const round = roundOf(tx);
    if (round.preparing) refuse("The next round is being prepared. Try again in a minute.");
    const planets = everyPlanet(tx);
    const resized = values.galaxies !== before.galaxies || values.systems !== before.systems;
    if (resized) {
        // Pirates that are about to go do not count.
        const outside = planets.find(
            ({ id, ownerId }) => ownerId !== PIRATES && !isWithin(parseCoordinate(id), values),
        );
        if (outside)
            refuse(`The map has to hold the planet at ${outside.id.replaceAll("-", ":")}.`);
    }
    const [gate] = gatesOf(round);
    if (!round.endedAt && gate?.level >= values.gateLevels)
        refuse(
            `A star gate has level ${gate.level} already; it takes more levels than that to win.`,
        );

    if (values.economySpeed !== before.economySpeed || values.fleetSpeed !== before.fleetSpeed)
        settleAccounts(tx, planets, before, now);
    tx.db.set(SETTINGS, "universe", { ...read(tx, SETTINGS, "universe"), ...values });
    // Homes are counted through systems and galaxies; taken places are passed over.
    if (resized) tx.db.set(SETTINGS, "homes", { next: 0 });
    const moved = removePirates(tx, values.pirates) + foundPirates(tx, values.pirates, now);
    if (bots !== botsPlaying(tx))
        settleBots(tx, { count: bots, universe: universeOf(tx), now, show });
    for (const id of [...onlinePeople()].slice(0, TOLD)) tell(tx, id, "planet");
    return moved > 0;
}
