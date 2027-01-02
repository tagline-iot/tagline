// A computer player sends fleets out: to colonize, to spy and to raid.
import { transaction } from "tagline:data";
import { fairGame, raid } from "../../rules/bot.js";
import {
    distance,
    fleetSlots,
    parseCoordinate,
    planetId,
    POSITIONS,
    showCoordinate,
} from "../../rules/fleet.js";
import { treaties } from "../../rules/friends.js";
import { planetLimit } from "../../rules/galaxy.js";
import { isProtected } from "../../rules/protection.js";
import { raiseAlarm } from "../alarm.js";
import { alliesOf } from "../diplomacy.js";
import { sendFleet } from "../missions/send.js";
import { planetNow } from "../planets.js";
import { playerNow } from "../players.js";
import { onlinePeople } from "../presence.js";
import { BOTS, PIRATES, PLAYERS, read } from "../store.js";
import { ALL, everyone, firstOf, MINUTE, ownReports, rankingNow, wholeMap } from "./common.js";

// How far a bot looks for a target, in systems.
const REACH = 25;

// A report older than this says little.
const FRESH_MS = 10 * MINUTE;

// Between two visits of a bot to the same planet.
const REST_MS = 5 * MINUTE;

/** Colonizes, raids or spies, whichever is possible first. */
export async function sendOut(turn) {
    const { id, bot, player, universe, random, now, skill, show } = turn;
    if (player.fleets >= fleetSlots(player)) return null;
    const from = player.home;
    const [map, ranking, people] = [await wholeMap(), await rankingNow(), onlinePeople()];
    const { planet, all, allies, sheltered } = transaction((tx) => {
        return {
            planet: planetNow(tx, from, universe, now).planet,
            all: everyone(tx),
            allies: new Set([
                ...alliesOf(tx, player),
                ...treaties(player.peace).map(([one]) => one),
            ]),
            // The others are away, and left alone for that.
            sheltered: new Set(
                [...people].filter((one) => isProtected(read(tx, PLAYERS, one), now)),
            ),
        };
    });
    if (planet.battle) return null;
    const here = parseCoordinate(from);
    const pointsOf = (who) => ranking.find((row) => row.id === who)?.total ?? 0;
    const send = (type, to, units) => (tx) => {
        const order = { type, to: showCoordinate(parseCoordinate(to)), units, percent: 100 };
        const sender = playerNow(tx, id, now);
        const { mission } = sendFleet(tx, {
            planetId: from,
            player: sender,
            universe,
            now,
            ...order,
        });
        const visits = { [to]: { ...bot.visits[to], [type]: now } };
        tx.db.update(BOTS, id, { visits });
        if (type !== "attack") return;
        raiseAlarm(tx, mission, { now, show });
        if (mission.targetOwnerId !== PIRATES)
            tx.db.update(BOTS, ALL, { raids: { [mission.targetOwnerId]: now } });
    };

    if (planet.units.colony_ship > 0 && player.planets.length < planetLimit(player.research)) {
        const free = nearestFree(here, map, universe);
        const done = free && firstOf([["colonize", send("colonize", free, { colony_ship: 1 })]]);
        if (done) return done;
    }

    const targets = Object.entries(map)
        .map(([to, { ownerId }]) => ({ to, ownerId, far: distance(here, parseCoordinate(to)) }))
        .filter(({ far }) => far <= 2700 + 95 * REACH)
        .filter(({ ownerId }) =>
            fairGame({
                own: ownerId === id,
                ally: allies.has(ownerId),
                sheltered: sheltered.has(ownerId),
                pirate: ownerId === PIRATES,
                isBot: all.ids.includes(ownerId),
                online: people.has(ownerId),
                points: { own: pointsOf(id), theirs: pointsOf(ownerId) },
                raidedAt: all.raids[ownerId] ?? 0,
                truceUntil: bot.truces[ownerId] ?? 0,
                grudge: bot.grudges[ownerId] > now,
                now,
            }),
        );
    const fair = new Set(targets.map(({ to }) => to));

    const reports = await ownReports(id, now - FRESH_MS);
    const raids = reports
        .filter(({ data }) => data.kind === "spy" && fair.has(data.details.target))
        .filter(({ data }) => (bot.visits[data.details.target]?.attack ?? 0) < data.at)
        .slice(0, 3)
        .flatMap(({ id: seed, data: { details: report } }) => {
            const plan = raid({ planet, player, report, seed, universe, skill });
            return plan ? [{ ...plan, target: report.target }] : [];
        })
        .sort((a, b) => b.worth - a.worth)
        .map(({ units, target }) => [`attack ${target}`, send("attack", target, units)]);
    const done = firstOf(raids);
    if (done) return done;

    const probes = planet.units.espionage_probe ?? 0;
    if (probes === 0) return null;
    // Grudges first, then whoever is near; not always the very nearest.
    const rested = targets.filter(({ to }) => {
        const { spy = 0, attack = 0 } = bot.visits[to] ?? {};
        return Math.max(spy, attack) < now - REST_MS;
    });
    const weight = ({ ownerId, far }) => far * (bot.grudges[ownerId] > now ? 0.1 : 0.6 + random());
    const [next] = rested
        .map((target) => ({ ...target, weight: weight(target) }))
        .sort((a, b) => a.weight - b.weight);
    if (!next) return null;
    return firstOf([
        [`spy ${next.to}`, send("spy", next.to, { espionage_probe: Math.min(probes, 5) })],
    ]);
}

function nearestFree({ galaxy, system }, map, { systems }) {
    for (let step = 0; step < REACH && system + step <= systems; step += 1)
        for (const position of [8, 7, 9, 6, 10, 5, 4, 11, 12, 3]) {
            const id = planetId({ galaxy, system: system + step, position });
            if (position <= POSITIONS && !map[id] && parseCoordinate(id)) return id;
        }
    return null;
}
