// A computer player protects its ships: from an attack, and while it is away.
import { db, transaction } from "tagline:data";
import { brace, escape } from "../../rules/bot.js";
import { distance, parseCoordinate, showCoordinate } from "../../rules/fleet.js";
import { stands } from "../../rules/habits.js";
import { isHostile } from "../../rules/missions.js";
import { SHIPS } from "../../rules/objects.js";
import { spentOnUnits } from "../../rules/score.js";
import { sendFleet } from "../missions/send.js";
import { orderUnits, planetNow } from "../planets.js";
import { playerNow } from "../players.js";
import { MISSIONS, PIRATES, refuse } from "../store.js";
import { firstOf, rankingNow, wholeMap } from "./common.js";

// Time for a battle to end before a fleet that fled comes back.
const AFTERMATH_MS = 30_000;

/**
 * A fleet is coming, and the bot has noticed. Like a person it is told who
 * sent it, not what it consists of. Returns what it did, or null.
 */
export async function react(turn) {
    const { id, now, player, universe } = turn;
    const { docs } = await db.query(MISSIONS, {
        where: [["targetOwnerId", "==", id]],
        limit: 100,
    });
    const coming = docs
        .map(({ data }) => data)
        .filter(
            (data) =>
                isHostile(data) &&
                data.type !== "spy" &&
                data.status === "outbound" &&
                data.arrivesAt > now,
        );
    if (coming.length === 0) return null;
    const ranking = await rankingNow();
    const threatened = new Set(coming.map(({ to }) => to));
    const done = [];
    for (const from of threatened) {
        const fleets = coming.filter(({ to }) => to === from);
        const senders = new Set(fleets.map(({ ownerId }) => ownerId));
        const theirs = ranking
            .filter((row) => senders.has(row.id))
            .reduce((sum, { military }) => sum + military * 1000, 0);
        const planet = transaction((tx) => planetNow(tx, from, universe, now).planet);
        if (planet.battle) continue;
        if (!stands(spentOnUnits(planet.units), theirs)) {
            const last = Math.max(...fleets.map(({ arrivesAt }) => arrivesAt));
            const until = last + AFTERMATH_MS;
            done.push(await flee(turn, { from, until, threatened, carry: true }));
        }
        done.push(
            firstOf([
                [
                    "braced",
                    (tx) => {
                        const current = planetNow(tx, from, universe, now).planet;
                        const order = brace(current, player.research);
                        if (!order) refuse("There is nothing to build defenses with.");
                        orderUnits(tx, {
                            planetId: from,
                            player: playerNow(tx, id, now),
                            unit: order.id,
                            count: order.count,
                            universe,
                            now,
                        });
                    },
                ],
            ]),
        );
    }
    return done.filter(Boolean).join(", ") || null;
}

/** Sends every ship of a planet on a round trip that ends after `until`. */
async function flee({ id, player, universe, now }, { from, until, threatened, carry }) {
    const here = parseCoordinate(from);
    const far = (to) => distance(here, parseCoordinate(to));
    const nearest = (places) => places.toSorted((a, b) => far(a) - far(b))[0];
    const own = nearest(player.planets.filter((to) => to !== from && !threatened?.has(to)));
    // Without another planet the ships go to see some pirates, with empty holds.
    const to =
        own ??
        nearest(
            Object.entries(await wholeMap())
                .filter(([, { ownerId }]) => ownerId === PIRATES)
                .map(([place]) => place),
        );
    if (!to) return null;
    return firstOf([
        [
            `fled ${from}`,
            (tx) => {
                const { planet } = planetNow(tx, from, universe, now);
                const plan = escape({
                    planet,
                    player,
                    target: parseCoordinate(to),
                    away: until - now,
                    universe,
                    carry: carry && to === own,
                });
                if (!plan) refuse("Nothing can fly.");
                sendFleet(tx, {
                    planetId: from,
                    player: playerNow(tx, id, now),
                    type: "transport",
                    to: showCoordinate(parseCoordinate(to)),
                    ...plan,
                    universe,
                    now,
                });
            },
        ],
    ]);
}

// Ships worth less than this stay at home.
const WORTH_HIDING = 50_000;

/** Before it leaves, a careful bot sends its fleet where nobody can shoot at it. */
export async function keepSafe(turn, until) {
    const { player, universe, now } = turn;
    const { home } = player;
    const planet = transaction((tx) => planetNow(tx, home, universe, now).planet);
    const ships = Object.fromEntries(
        Object.entries(planet.units).filter(([unit]) => SHIPS.includes(unit)),
    );
    if (planet.battle || spentOnUnits(ships) < WORTH_HIDING) return null;
    return flee(turn, { from: home, until });
}
