// Computer players. A bot is a player like any other, without an account to
// sign in with, and gives the orders a person gives, through the same
// functions. It knows what its own pages would show: the map, the ranking,
// its reports and messages.
//
//   game_bots/<player id> = { character, playing, online, until, nextAt, turns,
//                             readAt, truces, grudges, visits }
//   game_bots/all         = { ids, online, raids, spokeAt }   what others need of them
//
// The schedule game-bots (tasks/bots.js) calls takeTurn() for each whose
// `nextAt` has come. A turn is one thing, as a person does one thing between
// two looks at the screen; then the bot thinks for a while. It comes and goes,
// and does nothing while it is away.
import { db, transaction } from "tagline:data";
import { log } from "tagline:log";
import {
    bestOffer,
    CHARACTERS,
    fairGame,
    ideas,
    line,
    raid,
    relief,
    surplus,
    topicOf,
} from "../rules/bot.js";
import { isPact } from "../rules/friends.js";
import { distance, parseCoordinate, planetId, POSITIONS, showCoordinate } from "../rules/fleet.js";
import { MOST_BOTS } from "../rules/settings.js";
import { planetLimit } from "../rules/galaxy.js";
import { isProtected } from "../rules/protection.js";
import { between, randomFrom } from "../rules/random.js";
import { Message, MessageToast } from "../views/chat.js";
import { StatusMark } from "../views/status.js";
import { raiseAlarm } from "./alarm.js";
import { conversationsOf, markRead, roomOf, say } from "./chat.js";
import { alliesOf, entriesOf, negotiate } from "./diplomacy.js";
import { tellWorld } from "./live.js";
import { MAP_IDS } from "./map.js";
import { deal } from "./market.js";
import { fleetSlots, isHostile, join, recallFleet, sendFleet } from "./missions.js";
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

/** The bots whose turn it is, longest waiting first. */
export async function dueBots(now) {
    const { docs } = await db.query(BOTS, { limit: MOST_BOTS + 1 });
    return docs
        .filter(({ id, data }) => id !== ALL && data.playing && data.nextAt <= now)
        .sort((a, b) => a.data.nextAt - b.data.nextAt)
        .map(({ id }) => id);
}

export async function takeTurn(id, now) {
    const turn = transaction((tx) => {
        const bot = read(tx, BOTS, id);
        const universe = universeOf(tx);
        const random = randomFrom(`${id}:${bot.turns}`);
        const pace = universe.botPace;
        const wait = (from, to) => now + between(random, from, to) * pace;
        // Written first: a turn that fails is not repeated at once.
        tx.db.update(BOTS, id, { turns: bot.turns + 1, nextAt: wait(5000, 25_000) });
        let player = playerNow(tx, id, now);
        if (!player.race) {
            // From before there were races.
            const [, , race, character] = NAMES.find(([name]) => playerIdOf(name) === id);
            chooseIdentity(tx, { player, race, character, universe, now });
            player = playerNow(tx, id, now);
        }
        return { tx, id, bot, player, universe, random, wait, now };
    });
    const { bot, random, wait } = turn;
    const character = CHARACTERS[bot.character];
    const minutes = ([from, to]) => wait(from * MINUTE, to * MINUTE);

    if (!bot.online) {
        const until = minutes(character.online);
        transaction((tx) => {
            show(tx, id, true, now);
            tx.db.update(BOTS, id, { online: true, until });
        });
        if (random() < 0.3) speak(turn, "arrive");
        return "came";
    }
    if (bot.until <= now) {
        if (random() < 0.2) speak(turn, "leave");
        const nextAt = minutes(character.away);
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
    if (random() < 0.15) {
        const traded = await trade(turn);
        if (traded) return traded;
    }
    if (random() < character.raids || news.wronged) {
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
function manage({ id, bot, player, universe, random, now }) {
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
            return ideas({ planet: current, player, owned, character, universe, mayColonize });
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
/** Colonizes, raids or spies, whichever is possible first. */
async function sendOut(turn) {
    const { id, bot, player, universe, random, now } = turn;
    if (player.fleets >= fleetSlots(player)) return null;
    const from = player.home;
    const [blocks, ranking, people] = [
        await db.getMany(MAP, MAP_IDS),
        (await db.get(RANKINGS, "current"))?.data.players ?? [],
        onlinePeople(),
    ];
    const map = Object.assign({}, ...blocks.map((block) => block?.data.planets));
    const { planet, all, allies, sheltered } = transaction((tx) => {
        return {
            planet: planetNow(tx, from, universe, now).planet,
            all: everyone(tx),
            allies: new Set(alliesOf(tx, player)),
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
        .flatMap(({ id: seed, data }) => {
            const units = raid({ planet, player, report: data.details, seed });
            const { target } = data.details;
            return units ? [[`attack ${target}`, send("attack", target, units)]] : [];
        });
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
            if (agreed)
                transaction((tx) =>
                    tx.db.update(BOTS, id, { truces: { [last.from]: now + 120 * MINUTE } }),
                );
            else topic = "war";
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
