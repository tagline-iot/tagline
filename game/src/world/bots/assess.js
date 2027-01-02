// How good a computer player is: it follows the people around it (rules/habits.js).
import { db, transaction } from "tagline:data";
import { log } from "tagline:log";
import { distance, parseCoordinate } from "../../rules/fleet.js";
import { judge, judgedEvery, rivalsOf } from "../../rules/habits.js";
import { onlinePeople } from "../presence.js";
import { BOTS, PRESENCE } from "../store.js";
import { everyone, MINUTE, rankingNow, wholeMap } from "./common.js";

// Whom a bot compares itself with: people this many systems around its home,
// who were here within a day.
const NEIGHBOURS = 50;

const ACTIVE_MS = 24 * 60 * MINUTE;

/** Now and then, adapts the skill to how the people around are doing. */
export async function assess({ id, bot, player, universe, now, skill }) {
    if ((bot.judgedAt ?? 0) > now - judgedEvery(universe)) return;
    const home = parseCoordinate(player.home);
    const near = new Set(
        Object.entries(await wholeMap())
            .filter(([place]) => distance(home, parseCoordinate(place)) <= 2700 + 95 * NEIGHBOURS)
            .map(([, { ownerId }]) => ownerId),
    );
    const ranking = await rankingNow();
    const bots = transaction((tx) => everyone(tx).ids);
    const people = ranking.filter((row) => near.has(row.id) && !bots.includes(row.id));
    const online = onlinePeople();
    const seen = await db.getMany(
        PRESENCE,
        people.map((row) => row.id),
    );
    const active = people.filter(
        (row, index) => online.has(row.id) || seen[index]?.data.seenAt > now - ACTIVE_MS,
    );
    const rivals = rivalsOf(active);
    const own = ranking.find((row) => row.id === id)?.total ?? 0;
    const next = judge(skill, { own, rivals, before: bot.rivals });
    if (next !== skill) log.info(`skill of ${id}: ${skill.toFixed(2)} -> ${next}`);
    transaction((tx) => tx.db.update(BOTS, id, { skill: next, judgedAt: now, rivals }));
}
