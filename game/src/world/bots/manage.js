// A computer player builds: planets, research and the shipyard.
import { transaction } from "tagline:data";
import { ideas } from "../../rules/bot.js";
import { planetLimit } from "../../rules/galaxy.js";
import { patienceOf } from "../../rules/habits.js";
import { join } from "../../rules/units.js";
import { orderBuilding, orderUnits, planetNow } from "../planets.js";
import { orderResearch, playerNow } from "../players.js";
import { MISSIONS } from "../store.js";
import { firstOf } from "./common.js";

/** Gives an order on one of the planets, or returns null. */
export function manage({ id, bot, player, universe, random, now, skill }) {
    const patience = patienceOf(skill, random);
    const start = Math.floor(random() * player.planets.length);
    const planets = [...player.planets.slice(start), ...player.planets.slice(0, start)];
    for (const planet of planets) {
        const orders = transaction((tx) => {
            const current = planetNow(tx, planet, universe, now)?.planet;
            if (!current || current.battle) return [];
            const { docs } = tx.db.query(MISSIONS, { where: [["ownerId", "==", id]], limit: 50 });
            const ordered = current.yard.map((order) => ({
                [order.unit]: order.count - order.delivered,
            }));
            const owned = join(current.units, ...docs.map(({ data }) => data.units), ...ordered);
            const mayColonize = player.planets.length < planetLimit(player.research);
            const { character } = bot;
            return ideas({
                planet: current,
                player,
                owned,
                character,
                universe,
                mayColonize,
                patience,
            });
        });
        const done = firstOf(
            orders.slice(0, 4).map((order) => [
                `${order.kind} ${order.id}`,
                (tx) => {
                    const to = { planetId: planet, player: playerNow(tx, id, now), universe, now };
                    if (order.kind === "build") orderBuilding(tx, { ...to, building: order.id });
                    else if (order.kind === "research")
                        orderResearch(tx, { ...to, tech: order.id });
                    else orderUnits(tx, { ...to, unit: order.id, count: order.count });
                },
            ]),
        );
        if (done) return done;
    }
    return null;
}
