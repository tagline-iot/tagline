// Computer players. A bot is a player like any other, without an account to
// sign in with, and gives the orders a person gives, through the same
// functions. It knows what its own pages would show: the map, the ranking,
// its reports and messages.
//
//   game_bots/<player id> = { character, playing, online, until, nextAt, turns,
//                             readAt, truces, grudges, visits, declined,
//                             skill, judgedAt, rivals,   how good it is (rules/habits.js)
//                             alarmAt }                  when it notices an attack
//   game_bots/all         = { ids, online, raids, spokeAt }   what others need of them
//
// The schedule game-bots (tasks/bots.js) calls takeTurn() for each whose
// `nextAt` has come. A turn is one thing, as a person does one thing between
// two looks at the screen; then the bot thinks for a while. It comes and goes,
// and does nothing while it is away or asleep, unless it notices an attack:
// world/alarm.js sets `alarmAt` when the fleet sets out, so nobody has to look.
import { db, transaction } from "tagline:data";
import { log } from "tagline:log";
import {
    bestOffer,
    brace,
    CHARACTERS,
    escape,
    fairGame,
    ideas,
    line,
    raid,
    relief,
    surplus,
    topicOf,
} from "../rules/bot.js";
import { isPact, treaties } from "../rules/friends.js";
import {
    absence,
    asleepUntil,
    CAREFUL,
    dawdles,
    drive,
    judge,
    judgedEvery,
    LIGHT_SLEEPER,
    patienceOf,
    rivalsOf,
    skillOf,
    stands,
} from "../rules/habits.js";
import {
    distance,
    fleetSlots,
    parseCoordinate,
    planetId,
    POSITIONS,
    showCoordinate,
} from "../rules/fleet.js";
import { MOST_BOTS } from "../rules/settings.js";
import { planetLimit } from "../rules/galaxy.js";
import { SHIPS } from "../rules/objects.js";
import { isProtected } from "../rules/protection.js";
import { between, randomFrom } from "../rules/random.js";
import { spentOnUnits } from "../rules/score.js";
import { Message, MessageToast } from "../views/chat.js";
import { StatusMark } from "../views/status.js";
import { raiseAlarm } from "./alarm.js";
import { conversationsOf, markRead, roomOf, say } from "./chat.js";
import { alliesOf, entriesOf, negotiate } from "./diplomacy.js";
import { tellWorld } from "./live.js";
import { MAP_IDS } from "./map.js";
import { deal } from "./market.js";
import { isHostile, join, recallFleet, sendFleet } from "./missions.js";
import { orderBuilding, orderUnits, planetNow } from "./planets.js";
import { chooseIdentity, createPlayer, orderResearch, playerIdOf, playerNow } from "./players.js";
import { onlinePeople, statusEvent } from "./presence.js";
import {
    BATTLES,
    BOTS,
    MAP,
    MESSAGES,
    MISSIONS,
    OFFERS,
    PIRATES,
    PLAYERS,
    PRESENCE,
    RANKINGS,
    read,
    refuse,
    Refusal,
    REPORTS,
    universeOf,
} from "./store.js";

const MINUTE = 60_000;
const ALL = "all";

// Name, way to play (rules/bot.js), race and character.
const NAMES = [
    ["OldBoris", "miner", "terran", "overseer"],
    ["LunaTide", "raider", "zikk", "scout"],
    ["Tycho", "turtle", "axiom", "engineer"],
    ["IronVega", "warlord", "vorrak", "admiral"],
    ["Kolibri", "miner", "sylith", "trader"],
    ["Marauder77", "raider", "terran", "admiral"],
    ["nebula_kat", "turtle", "quorl", "scientist"],
    ["Sable", "warlord", "zikk", "admiral"],
    ["Quasar", "raider", "quorl", "scout"],
    ["Mirabel", "miner", "sylith", "overseer"],
    ["Dr_Orbit", "turtle", "terran", "scientist"],
    ["Hektor", "warlord", "vorrak", "engineer"],
];

// Spread over the day, so that some are awake at any hour.
const bedtimeOf = (id) => (NAMES.findIndex(([name]) => playerIdOf(name) === id) * 7) % 24;

const everyone = (tx) => ({ ids: [], online: [], raids: {}, spokeAt: 0, ...read(tx, BOTS, ALL) });

/**
 * Lets `count` bots play: founds those that are missing, and sends the others
 * to sleep. Their planets stay.
 */
export function settleBots(tx, { count, universe, now }) {
    const all = everyone(tx);
    NAMES.forEach(([name, style, race, character], index) => {
        const id = playerIdOf(name);
        const bot = read(tx, BOTS, id);
        const playing = index < count;
        if (bot) {
            if (bot.playing && !playing && bot.online) show(tx, id, false, now);
            tx.db.update(BOTS, id, { playing, online: playing && bot.online });
        } else if (playing && !read(tx, PLAYERS, id)) {
            createPlayer(tx, { id, name, race, character }, { universe, now, bot: true });
            all.ids.push(id);
            tx.db.create(BOTS, id, {
                character: style,
                playing,
                online: false,
                until: 0,
                // They do not all come at once.
                nextAt: now + index * 7000,
                turns: 0,
                readAt: now,
                truces: {},
                grudges: {},
                visits: {},
                skill: skillOf(id),
                judgedAt: now,
                rivals: null,
                alarmAt: 0,
            });
        }
    });
    const awake = new Set(NAMES.slice(0, count).map(([name]) => playerIdOf(name)));
    const online = everyone(tx).online.filter((id) => awake.has(id));
    tx.db.set(BOTS, ALL, { ...all, online });
}

/** How many of them play. */
export const botsPlaying = (tx) =>
    everyone(tx).ids.filter((id) => read(tx, BOTS, id)?.playing).length;

/** Those who play, for the administrator: `{ name, character, skill, state }`. */
export function rosterOf(tx, now) {
    const { botSleepHours } = universeOf(tx);
    return everyone(tx)
        .ids.map((id) => ({ id, bot: read(tx, BOTS, id) }))
        .filter(({ bot }) => bot?.playing)
        .map(({ id, bot }) => {
            const asleep = asleepUntil(id, bedtimeOf(id), botSleepHours, now) > 0;
            const state = bot.online ? "online" : asleep ? "asleep" : "away";
            const { name } = read(tx, PLAYERS, id);
            return { name, character: bot.character, skill: skillOf(id, bot), state };
        });
}

/** Whether bots were ever founded here. */
export const haveBots = (tx) => read(tx, BOTS, ALL) !== null;

/** Shows a bot as online or not, as a page that opens or closes does for a person. */
function show(tx, id, online, now) {
    const all = everyone(tx);
    const others = all.online.filter((other) => other !== id);
    tx.db.set(BOTS, ALL, { ...all, online: online ? [...others, id] : others });
    const { name, face } = playerNow(tx, id, now);
    tx.db.set(PRESENCE, id, { name, face, seenAt: now });
    tellWorld(tx, statusEvent(id), String(StatusMark(online)));
    if (online) tellWorld(tx, "commanders");
}

const dueAt = ({ nextAt, alarmAt }) => (alarmAt > 0 ? Math.min(nextAt, alarmAt) : nextAt);

/** The bots whose turn it is, longest waiting first. */
export async function dueBots(now) {
    const { docs } = await db.query(BOTS, { limit: MOST_BOTS + 1 });
    return docs
        .filter(({ id, data }) => id !== ALL && data.playing && dueAt(data) <= now)
        .sort((a, b) => dueAt(a.data) - dueAt(b.data))
        .map(({ id }) => id);
}

export async function takeTurn(id, now) {
    const turn = transaction((tx) => {
        const bot = read(tx, BOTS, id);
        const universe = universeOf(tx);
        const random = randomFrom(`${id}:${bot.turns}`);
        const pace = universe.botPace;
        const wait = (from, to) => now + between(random, from, to) * pace;
        const alarmed = bot.alarmAt > 0 && bot.alarmAt <= now;
        // Written first: a turn that fails is not repeated at once.
        tx.db.update(BOTS, id, {
            turns: bot.turns + 1,
            // Someone who only looks up because of an attack comes back as planned.
            ...((bot.online || !alarmed) && { nextAt: wait(5000, 25_000) }),
            ...(alarmed && { alarmAt: 0 }),
        });
        let player = playerNow(tx, id, now);
        if (!player.race) {
            // From before there were races.
            const [, , race, character] = NAMES.find(([name]) => playerIdOf(name) === id);
            chooseIdentity(tx, { player, race, character, universe, now });
            player = playerNow(tx, id, now);
        }
        const skill = skillOf(id, bot);
        return { tx, id, bot, player, universe, random, wait, now, skill, alarmed };
    });
    const { bot, random, wait, skill, universe, alarmed } = turn;
    const character = CHARACTERS[bot.character];
    const minutes = ([from, to], times = 1) => wait(from * MINUTE * times, to * MINUTE * times);
    const morning = asleepUntil(id, bedtimeOf(id), universe.botSleepHours, now);

    if (alarmed && (!morning || skill >= LIGHT_SLEEPER)) {
        const done = await react(turn);
        if (done || !bot.online) return done ?? "looked up";
    }
    if (!bot.online) {
        if (alarmed && bot.nextAt > now) return "slept through an attack";
        if (morning) {
            transaction((tx) => tx.db.update(BOTS, id, { nextAt: morning }));
            return "sleeps";
        }
        const until = minutes(character.online);
        transaction((tx) => {
            show(tx, id, true, now);
            tx.db.update(BOTS, id, { online: true, until });
        });
        await assess(turn);
        if (random() < 0.3) speak(turn, "arrive");
        return "came";
    }
    if (bot.until <= now || morning) {
        if (random() < 0.2) speak(turn, "leave");
        const nextAt = morning || minutes(character.away, absence(skill));
        if (skill >= CAREFUL) await keepSafe(turn, nextAt);
        transaction((tx) => {
            show(tx, id, false, now);
            tx.db.update(BOTS, id, { online: false, nextAt });
        });
        return "left";
    }
    const news = await readReports(turn);
    if (await answer(turn)) return "answered";
    const reply = decide(turn) ?? (await standBy(turn));
    if (reply) return reply;
    if (dawdles(skill, random)) return "dawdled";
    if (random() < 0.15) {
        const traded = await trade(turn);
        if (traded) return traded;
    }
    if (random() < character.raids * drive(skill) || news.wronged) {
        const sent = await sendOut(turn);
        if (sent) return sent;
    }
    return manage(turn) ?? (await sendOut(turn)) ?? "waited";
}

/** Tries one order after the other until one is not refused; returns its name or null. */
function firstOf(orders) {
    for (const [name, give] of orders) {
        try {
            transaction(give);
            return name;
        } catch (error) {
            // A person would read the message and try something else.
            if (!(error instanceof Refusal)) throw error;
            log.debug(`${name}: ${error.message}`);
        }
    }
    return null;
}

// --- Planets --------------------------------------------------------------------------------

/** Gives an order on one of the planets, or returns null. */
function manage({ id, bot, player, universe, random, now, skill }) {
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

// --- Fleets ----------------------------------------------------------------------------------

// How far a bot looks for a target, in systems.
const REACH = 25;
// A report older than this says little.
const FRESH_MS = 10 * MINUTE;
// Between two visits of a bot to the same planet.
const REST_MS = 5 * MINUTE;

async function wholeMap() {
    const blocks = await db.getMany(MAP, MAP_IDS);
    return Object.assign({}, ...blocks.map((block) => block?.data.planets));
}

const rankingNow = async () => (await db.get(RANKINGS, "current"))?.data.players ?? [];

/** Colonizes, raids or spies, whichever is possible first. */
async function sendOut(turn) {
    const { id, bot, player, universe, random, now, skill } = turn;
    if (player.fleets >= fleetSlots(player)) return null;
    const from = player.home;
    const [map, ranking, people] = [
        await wholeMap(),
        await rankingNow(),
        onlinePeople(),
    ];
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
        raiseAlarm(tx, mission, now);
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

// --- Danger ---------------------------------------------------------------------------------

// Time for a battle to end before a fleet that fled comes back.
const AFTERMATH_MS = 30_000;

/**
 * A fleet is coming, and the bot has noticed. Like a person it is told who
 * sent it, not what it consists of. Returns what it did, or null.
 */
async function react(turn) {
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
async function keepSafe(turn, until) {
    const { player, universe, now } = turn;
    const { home } = player;
    const planet = transaction((tx) => planetNow(tx, home, universe, now).planet);
    const ships = Object.fromEntries(
        Object.entries(planet.units).filter(([unit]) => SHIPS.includes(unit)),
    );
    if (planet.battle || spentOnUnits(ships) < WORTH_HIDING) return null;
    return flee(turn, { from: home, until });
}

// --- Difficulty ------------------------------------------------------------------------------

// Whom a bot compares itself with: people this many systems around its home,
// who were here within a day.
const NEIGHBOURS = 50;
const ACTIVE_MS = 24 * 60 * MINUTE;

/** Now and then, adapts the skill to how the people around are doing. */
async function assess({ id, bot, player, universe, now, skill }) {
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

function nearestFree({ galaxy, system }, map, { systems }) {
    for (let step = 0; step < REACH && system + step <= systems; step += 1)
        for (const position of [8, 7, 9, 6, 10, 5, 4, 11, 12, 3]) {
            const id = planetId({ galaxy, system: system + step, position });
            if (position <= POSITIONS && !map[id] && parseCoordinate(id)) return id;
        }
    return null;
}

async function ownReports(id, since) {
    const { docs } = await db.query(REPORTS, {
        where: [["playerId", "==", id]],
        orderBy: ["at", "desc"],
        limit: 20,
    });
    return docs.filter(({ data }) => data.at > since);
}

/**
 * Reads the battle reports that are new: remembers who attacked, and talks
 * about it. `wronged` when a person did.
 */
async function readReports(turn) {
    const { id, bot, now, random } = turn;
    const fresh = (await ownReports(id, bot.readAt)).filter(({ data }) => data.kind === "battle");
    transaction((tx) => tx.db.update(BOTS, id, { readAt: now }));
    let wronged = false;
    for (const { data } of fresh) {
        const battle = (await db.get(BATTLES, data.details.battleId))?.data;
        if (!battle) continue;
        const { attackerId, attackerName, place, result } = battle;
        if (attackerId === id) {
            const topic = result.winner === "attacker" ? "won" : "lost";
            if (random() < 0.25) speak(turn, topic, { words: { place } });
            continue;
        }
        wronged = true;
        transaction((tx) =>
            tx.db.update(BOTS, id, {
                grudges: { [attackerId]: now + 60 * MINUTE },
                truces: { [attackerId]: 0 },
            }),
        );
        const isBot = transaction((tx) => everyone(tx).ids.includes(attackerId));
        if (!isBot) speak(turn, "revenge", { to: attackerId, words: { name: attackerName } });
    }
    return { wronged };
}

// --- Friends and trade ----------------------------------------------------------------------

/** Answers a pact or an invitation, or returns null. */
function decide(turn) {
    const { id, bot, player, random, now } = turn;
    const { peace } = CHARACTERS[bot.character];
    const asked = entriesOf(player.pacts).find(([, { status }]) => status === "asked");
    if (asked) {
        const [who, { name }] = asked;
        const yes = !(bot.grudges[who] > now) && random() < peace;
        const what = yes ? "pact" : "endPact";
        const done = firstOf([
            [what, (tx) => negotiate(tx, { what, player: playerNow(tx, id, now), who: name, now })],
        ]);
        if (done) speak(turn, yes ? "pact" : "war", { to: who });
        return done;
    }
    const offered = entriesOf(player.peace).find(([, { status }]) => status === "asked");
    if (offered) {
        const [who, { name }] = offered;
        // Who asks again and again hears the same for a while.
        const no = bot.grudges[who] > now || bot.declined?.[who] > now || random() >= peace;
        const what = no ? "endPeace" : "peace";
        const done = firstOf([
            [
                what,
                (tx) => {
                    negotiate(tx, { what, player: playerNow(tx, id, now), who: name, now });
                    if (no && !(bot.declined?.[who] > now))
                        tx.db.update(BOTS, id, { declined: { [who]: now + 60 * MINUTE } });
                },
            ],
        ]);
        if (done) speak(turn, no ? "war" : "peace", { to: who });
        return done;
    }
    const [invite] = entriesOf(player.invites);
    if (!invite) return null;
    const what = !player.alliance && random() < peace ? "apply" : "refuseInvite";
    return firstOf([
        [
            what,
            (tx) =>
                negotiate(tx, { what, player: playerNow(tx, id, now), alliance: invite[0], now }),
        ],
    ]);
}

// How long a fleet stays with an ally after the last threat.
const GUARD_MS = 2 * MINUTE;

/** Helps an ally with a pact who is attacked, and calls the help home later. */
async function standBy({ id, player, universe, now }) {
    const partners = entriesOf(player.pacts).filter(([, pact]) => isPact(pact));
    const own = await db.query(MISSIONS, { where: [["ownerId", "==", id]], limit: 50 });
    const threats = [];
    for (const [who] of partners.slice(0, 5)) {
        const { docs } = await db.query(MISSIONS, {
            where: [["targetOwnerId", "==", who]],
            limit: 50,
        });
        threats.push(
            ...docs
                .map(({ data }) => data)
                .filter(
                    (data) => isHostile(data) && data.type !== "spy" && data.status === "outbound",
                ),
        );
    }
    const helping = own.docs.filter(
        ({ data }) => data.type === "defend" && data.status !== "returning",
    );
    const idle = helping.find(
        ({ data }) =>
            data.status === "holding" &&
            !data.battle &&
            data.arrivesAt < now - GUARD_MS * universe.botPace &&
            !threats.some(({ to }) => to === data.to),
    );
    if (idle)
        return firstOf([["recall", (tx) => recallFleet(tx, { missionId: idle.id, player, now })]]);
    const threat = threats.find(
        ({ to, ownerId }) => ownerId !== id && !helping.some(({ data }) => data.to === to),
    );
    if (!threat || player.fleets >= fleetSlots(player)) return null;
    return firstOf([
        [
            `defend ${threat.to}`,
            (tx) => {
                const { planet } = planetNow(tx, player.home, universe, now);
                const units = relief(planet.units);
                if (!units) refuse("There is nothing to send.");
                const to = showCoordinate(parseCoordinate(threat.to));
                const { mission } = sendFleet(tx, {
                    planetId: player.home,
                    player: playerNow(tx, id, now),
                    type: "defend",
                    to,
                    units,
                    percent: 100,
                    universe,
                    now,
                });
                if (mission.arrivesAt > threat.arrivesAt) refuse("It would come too late.");
            },
        ],
    ]);
}

/** Takes a good offer on the market, or makes one. */
async function trade({ id, player, universe, now }) {
    const { docs } = await db.query(OFFERS, { orderBy: ["at", "desc"], limit: 50 });
    const { home } = player;
    const stores = transaction((tx) => planetNow(tx, home, universe, now).planet.resources);
    const order = (what, more) => [
        `${what} trade`,
        (tx) =>
            deal(tx, {
                what,
                ...more,
                planetId: home,
                player: playerNow(tx, id, now),
                universe,
                now,
            }),
    ];
    const good = bestOffer(
        docs.filter(({ data }) => data.sellerId !== id),
        stores,
    );
    if (good) return firstOf([order("take", { offer: good.id })]);
    const open = docs.filter(({ data }) => data.sellerId === id);
    // An offer nobody took for long is taken back; the goods are wanted elsewhere.
    const old = open.find(({ data }) => data.at < now - 20 * MINUTE);
    if (old) return firstOf([order("withdraw", { offer: old.id })]);
    const extra = open.length < 2 && surplus(stores);
    return extra ? firstOf([order("offer", extra)]) : null;
}

// --- Talk ----------------------------------------------------------------------------------------

/** Says something to `to`, or to everyone; there, bots do not fill the room. */
function speak({ id, player, now, random }, topic, { to, words, after } = {}) {
    return firstOf([
        [
            `say ${topic}`,
            (tx) => {
                const all = everyone(tx);
                if (!to && !after && all.spokeAt > now - 2 * MINUTE) return;
                say(tx, {
                    player: playerNow(tx, id, now),
                    to,
                    text: line(topic, random, { words, race: player.race }),
                    now,
                    show: (message) => String(Message(message)),
                    notify: (message, recipient) => String(MessageToast(LINKS, message, recipient)),
                });
                if (!to) tx.db.update(BOTS, ALL, { spokeAt: now });
            },
        ],
    ]);
}

// The address of the web app, whose function has the name "game".
let mount = "";
const LINKS = { url: (path) => `${mount}${path}` };
export const mountedAt = (tenant) => {
    mount = `/fn/${tenant}/game`;
};

/** Answers one message: a private one, or one to everyone that names the bot. */
async function answer(turn) {
    const { id, bot, player, random, now } = turn;
    const waiting = transaction((tx) => conversationsOf(tx, id).find(({ unread }) => unread > 0));
    if (waiting) {
        const [last] = await messagesIn(roomOf(id, waiting.id), 1);
        transaction((tx) => markRead(tx, id, waiting.id));
        if (!last || last.from === id) return false;
        let topic = topicOf(last.text);
        if (topic === "peace") {
            const agreed =
                !(bot.grudges[last.from] > now) &&
                (bot.truces[last.from] > now || random() < CHARACTERS[bot.character].peace);
            if (agreed) {
                transaction((tx) =>
                    tx.db.update(BOTS, id, { truces: { [last.from]: now + 120 * MINUTE } }),
                );
                // And in writing, for as long as both want: an offer, or the answer to one.
                const order = { what: "peace", who: last.from, now };
                firstOf([
                    ["peace", (tx) => negotiate(tx, { ...order, player: playerNow(tx, id, now) })],
                ]);
            } else topic = "war";
        }
        return speak(turn, topic, { to: last.from, words: { name: last.fromName } });
    }
    const named = (await messagesIn(roomOf(id), 5)).find(
        ({ from, text, at }) =>
            at > bot.readAt &&
            from !== id &&
            text.toLowerCase().includes(player.name.toLowerCase()),
    );
    if (!named) return false;
    const topic = topicOf(named.text);
    // Treaties are made in private.
    const words = { name: named.fromName };
    return speak(turn, topic === "peace" ? "hello" : topic, { words, after: named });
}

async function messagesIn(room, limit) {
    const { docs } = await db.query(MESSAGES, {
        where: [["room", "==", room]],
        orderBy: ["at", "desc"],
        limit,
    });
    return docs.map(({ data }) => data);
}
