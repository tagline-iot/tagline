// How a computer player thinks: pure functions from what it can see to what
// it would do next. world/bots.js gives the orders, through the same doors as
// a person's, so nothing here can break a rule: a wrong idea is refused.
//
// A character is a list of goals. The first goals that are not reached decide
// what is built; what a goal still needs is found from the prerequisites, so
// a list only names what matters. When all are reached, they grow.
import { costOf, missing } from "./build.js";
import { dealFor, WORTH } from "./friends.js";
import { countUnits, fightRound, isOver, side, winner } from "./combat.js";
import { production, storage } from "./economy.js";
import { objectOf, SHIPS } from "./objects.js";
import { QUEUE_LIMIT } from "./planet.js";
import { randomFrom } from "./random.js";
import { covers, RESOURCES, scale, total } from "./resources.js";

const START = { metal_mine: 6, crystal_mine: 6, deuterium_synthesizer: 3, robot_factory: 2 };

/**
 * goals:  what to have, in this order
 * raids:  how likely a fleet is sent out when there is nothing to answer
 * peace:  how likely an offer of a truce is accepted
 * online: minutes per visit, away: minutes between visits
 */
export const CHARACTERS = {
    miner: {
        goals: [
            START,
            { metal_mine: 8, crystal_mine: 7, deuterium_synthesizer: 5, research_lab: 2 },
            { small_cargo: 5, rocket_launcher: 15, espionage_probe: 2, light_laser: 8 },
            { computer_technology: 1, astrophysics: 1, colony_ship: 1 },
        ],
        raids: 0.15,
        peace: 0.9,
        online: [6, 20],
        away: [4, 15],
    },
    raider: {
        goals: [
            START,
            { small_cargo: 2, light_fighter: 5, espionage_probe: 2 },
            { metal_mine: 7, crystal_mine: 6, computer_technology: 2, weapon_technology: 1 },
            { small_cargo: 12, light_fighter: 30, heavy_fighter: 10, rocket_launcher: 10 },
            { cruiser: 8, astrophysics: 1, colony_ship: 1 },
        ],
        raids: 0.7,
        peace: 0.4,
        online: [4, 12],
        away: [2, 8],
    },
    warlord: {
        goals: [
            START,
            { metal_mine: 7, crystal_mine: 6, deuterium_synthesizer: 5, light_fighter: 15 },
            { espionage_probe: 4, small_cargo: 6, weapon_technology: 2, armor_technology: 2 },
            { cruiser: 10, computer_technology: 2, rocket_launcher: 20 },
            { battle_ship: 5, large_cargo: 5, astrophysics: 1, colony_ship: 1 },
        ],
        raids: 0.5,
        peace: 0.1,
        online: [5, 15],
        away: [3, 12],
    },
    turtle: {
        goals: [
            START,
            { rocket_launcher: 25, metal_mine: 7, crystal_mine: 6 },
            { light_laser: 20, small_cargo: 4, espionage_probe: 2 },
            { heavy_laser: 8, small_shield_dome: 1, deuterium_synthesizer: 6 },
            { gauss_cannon: 4, ion_cannon: 4, astrophysics: 1, colony_ship: 1 },
        ],
        raids: 0.1,
        peace: 0.8,
        online: [5, 18],
        away: [4, 18],
    },
};

const MINES = ["metal_mine", "crystal_mine", "deuterium_synthesizer"];

const COLONY = [
    START,
    { metal_mine: 8, crystal_mine: 7, deuterium_synthesizer: 5, rocket_launcher: 15 },
];

const isUnit = (id) => ["ship", "defense"].includes(objectOf(id).kind);
// Only one of these fits on a planet's list of goals, however far it has come.
const FIXED = new Set(["small_shield_dome", "large_shield_dome", "colony_ship", "robot_factory"]);

/** What a goal amounts to after `grown` times through the list. */
const aim = (id, amount, grown) => {
    if (FIXED.has(id)) return amount;
    return isUnit(id) ? amount * 2 ** grown : amount + 2 * grown;
};

/** The first thing on the way to `id` that can be started now. */
function firstStep(id, state) {
    const [need] = missing(id, state.planet.buildings, state.player.research);
    return need ? firstStep(need.id, state) : id;
}

const reached = (id, wanted, { planet, player, owned }) => {
    const { kind } = objectOf(id);
    if (kind === "building") return (planet.buildings[id] ?? 0) >= wanted;
    if (kind === "research") return (player.research[id] ?? 0) >= wanted;
    return (owned[id] ?? 0) >= wanted;
};

/** The goals that are open, as `[id, amount]`: of one group of the list, and no later one. */
function openGoals(goals, state) {
    for (let grown = 0; grown < 12; grown += 1)
        for (const group of goals) {
            const open = Object.entries(group)
                .map(([id, amount]) => [id, aim(id, amount, grown)])
                .filter(([id, wanted]) => !reached(id, wanted, state));
            // A colony ship is of no use without a place for a colony.
            const useful = open.filter(([id]) => id !== "colony_ship" || state.mayColonize);
            if (useful.length > 0) return useful;
        }
    return [];
}

/**
 * What a character would order on a planet, best first:
 * `{ kind: "build" | "research" | "units", id, count }`. Each can be paid for
 * now. `owned` counts the units of the planet with those in flight and on order.
 */
export function ideas({ planet, player, owned, character, universe, mayColonize = false }) {
    const state = { planet, player, owned, mayColonize };
    const found = [];
    const limits = storage(planet);
    const level = (id) => planet.buildings[id] ?? 0;
    const idle = planet.queue.length === 0;

    const propose = (id, count = 1) => {
        const { kind } = objectOf(id);
        const price = costOf(
            id,
            kind === "building" ? level(id) + 1 : (player.research[id] ?? 0) + 1,
        );
        // Too dear for the stores: larger ones first.
        const tight = RESOURCES.find((name) => price[name] > limits[name]);
        if (tight) return id.endsWith("_store") ? undefined : propose(`${tight}_store`);
        if (!covers(planet.resources, price)) return undefined;
        if (kind === "building") return idle && found.push({ kind: "build", id });
        if (kind === "research") return !player.researching && found.push({ kind: "research", id });
        if (planet.yard.length >= Math.min(2, QUEUE_LIMIT)) return undefined;
        const most = Math.min(
            ...RESOURCES.filter((name) => price[name] > 0).map((name) =>
                Math.floor(planet.resources[name] / price[name]),
            ),
        );
        return found.push({ kind: "units", id, count: Math.min(count, most, 50) });
    };

    const { energy } = production(planet, player.research, universe, player.traits);
    if (energy.used > energy.produced) propose("solar_plant");
    for (const name of RESOURCES)
        if (planet.resources[name] >= 0.9 * limits[name]) propose(`${name}_store`);

    const goals = planet.home ? CHARACTERS[character].goals : COLONY;
    for (const [id, wanted] of openGoals(goals, state)) {
        const step = firstStep(id, state);
        propose(step, step === id && isUnit(id) ? wanted - (owned[id] ?? 0) : 1);
    }
    // Saving for something large, but with plenty at hand: a mine meanwhile.
    if (found.length === 0) {
        const price = (id) => total(costOf(id, level(id) + 1));
        const [mine] = MINES.toSorted((a, b) => price(a) - price(b));
        if (price(mine) < 0.4 * total(planet.resources)) propose(mine);
    }
    return found.filter(({ id }, index) => found.findIndex((other) => other.id === id) === index);
}

// --- Fleets ---------------------------------------------------------------------------

const FIGHTERS = SHIPS.filter(
    (id) => objectOf(id).attack >= 50 && !["colony_ship", "governor_ship"].includes(id),
);

const only = (units, ids) =>
    Object.fromEntries(ids.filter((id) => units[id] > 0).map((id) => [id, units[id]]));

// More than this many units would take too long to imagine.
const IMAGINED = 3000;

/**
 * The ships to raid with, or null if it is not worth it. `report` is the
 * details of the character's own espionage report. The battle is fought in
 * the head first, with dice of its own: the real ones may fall differently.
 */
export function raid({ planet, player, report, seed }) {
    if (!report.units) return null;
    const loot = total(scale(report.resources, 0.5));
    if (loot < 2000) return null;
    const fighters = only(planet.units, FIGHTERS);
    if (countUnits(fighters) === 0) return null;
    if (countUnits(fighters) + countUnits(report.units) > IMAGINED) return null;

    // What is not known of the defender's research is taken to be like ours.
    let state = {
        round: 0,
        attacker: side(fighters, player.research, player.traits),
        defender: side(report.units, report.research ?? player.research),
    };
    const random = randomFrom(`${seed}:imagined`);
    while (!isOver(state)) state = fightRound(state, random).state;
    if (winner(state) !== "attacker") return null;
    if (countUnits(state.attacker.units) < 0.7 * countUnits(fighters)) return null;

    const holds = { large_cargo: 25000, small_cargo: 5000 };
    const units = { ...fighters };
    let room = loot;
    for (const [id, hold] of Object.entries(holds)) {
        const count = Math.min(planet.units[id] ?? 0, Math.ceil(Math.max(0, room) / hold));
        if (count > 0) units[id] = count;
        room -= count * hold;
    }
    return units;
}

/** The ships to help an ally with, or null: half of the fighters. */
export function relief(units) {
    const ships = Object.fromEntries(
        Object.entries(only(units, FIGHTERS)).map(([id, count]) => [id, Math.floor(count / 2)]),
    );
    return countUnits(ships) >= 3 ? ships : null;
}

// --- Trade ----------------------------------------------------------------------------

/** The best of `offers` a planet can pay for without going short, or null. */
export function bestOffer(offers, have) {
    const fair = offers.filter(
        ({ data }) => dealFor(data) >= 0.95 && data.price <= 0.5 * have[data.want],
    );
    return fair.sort((a, b) => dealFor(b.data) - dealFor(a.data))[0] ?? null;
}

/** What to offer when one resource piles up and another runs out, or null. */
export function surplus(have) {
    const [least, , most] = RESOURCES.toSorted((a, b) => have[a] / WORTH[a] - have[b] / WORTH[b]);
    // Much more of one than of the other, by what they are worth.
    if (have[most] < 4000 || have[most] / WORTH[most] < 3 * (have[least] / WORTH[least]))
        return null;
    const amount = Math.floor((have[most] * 0.25) / 100) * 100;
    const price = Math.round((amount * WORTH[most]) / WORTH[least] / 50) * 50;
    return { give: most, amount, want: least, price };
}

const MINUTE = 60_000;
// Between two raids of any bots on the same person: a long time, and a short
// one for the bot they attacked.
const MERCY_MS = 15 * MINUTE;
const REVENGE_MS = 5 * MINUTE;
// Those with fewer points, or fewer than this share of the bot's, are left alone.
const BEGINNER = 30;
const WEAKER = 0.3;

/**
 * Says whether a player is fair game. Pirates always are. People are not
 * while they are away, as beginners, or when a bot has just raided them.
 */
export function fairGame(target) {
    const { own, ally, sheltered, pirate, isBot, online } = target;
    const { points, raidedAt, truceUntil, grudge, now } = target;
    if (own || ally || sheltered) return false;
    if (pirate) return true;
    if (truceUntil > now) return false;
    if (isBot) return true;
    if (!online || points.theirs < BEGINNER) return false;
    // Whoever attacked first is not spared for being small.
    if (grudge) return raidedAt < now - REVENGE_MS;
    return points.theirs >= WEAKER * points.own && raidedAt < now - MERCY_MS;
}

// --- Talk ---------------------------------------------------------------------------------

const LINES = {
    hello: ["Hi {name}!", "Hello commander.", "Hey {name}, how is it going?", "o7"],
    peace: ["Deal. No attacks from me for a while.", "Fine, truce. Do not make me regret it."],
    pact: ["Signed. Call me when they come.", "Your enemies are mine now."],
    war: ["Peace? With my fleet ready? No.", "Maybe when you are stronger.", "No thanks."],
    bot: ["I am a computer player, yes. I still play to win.", "CPU player here. Beep."],
    trade: ["Put it on the market, I look there now and then.", "Make a fair offer on the market."],
    threat: ["Come and try.", "My defenses say hello.", "Big words, {name}."],
    thanks: ["You are welcome.", "Any time."],
    other: [
        "Hm, let me think about that.",
        "Busy with my mines, talk later.",
        "Interesting.",
        "Maybe.",
    ],
    arrive: ["Hi all", "Back again. Did I miss anything?", "Morning, commanders", "Who is around?"],
    leave: ["Got to go, cu", "Good night all", "bbl"],
    won: ["{place} was worth the trip.", "Nice loot from {place}."],
    lost: ["Ouch, {place} was a mistake.", "Lost a fleet at {place}. My own fault."],
    revenge: ["You will hear from me, {name}.", "That was not nice, {name}. My turn next."],
};

// What only one race would say.
const VOICES = {
    terran: { hello: ["Good to hear a voice out here, {name}."] },
    vorrak: {
        hello: ["Bare your teeth, {name}!", "Speak quickly. The hunt waits."],
        threat: ["At last! Bring everything you have.", "I shall wear your hull plates."],
    },
    zikk: {
        hello: ["We greet the one called {name}.", "The hive hears you."],
        threat: ["We are many. You are one.", "Click. Click. Click."],
    },
    sylith: {
        hello: ["Sun on your leaves, {name}."],
        threat: ["Even gardens have thorns."],
    },
    quorl: {
        hello: ["We noticed you a century ago, {name}."],
        threat: ["We shall outlast this, too."],
    },
    axiom: {
        hello: ["GREETING ACCEPTED, {name}."],
        threat: ["THREAT LOGGED. PROBABILITY OF SUCCESS: 3 %."],
    },
};

const TOPICS = [
    ["bot", /\b(bots?|cpu|computer|human|real person|ai)\b/i],
    ["peace", /\b(peace|truce|ally|alliance|friends?|nap|pact)\b/i],
    ["trade", /\b(trade|sell|buy|crystal|metal|deuterium|resources?)\b/i],
    ["threat", /\b(attack|destroy|kill|crush|war|noob|revenge)\b/i],
    ["thanks", /\b(thanks?|thx|ty)\b/i],
    ["hello", /\b(hi|hello|hey|yo|morning|evening|o7)\b/i],
];

/** What a message is about. */
export const topicOf = (text) => TOPICS.find(([, words]) => words.test(text))?.[0] ?? "other";

export function line(topic, random, { words = {}, race } = {}) {
    const lines = [...LINES[topic], ...(VOICES[race]?.[topic] ?? [])];
    const text = lines[Math.floor(random() * lines.length)];
    return text.replace(/\{(\w+)\}/g, (_, word) => words[word] ?? "");
}
