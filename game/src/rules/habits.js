// How good a computer player is, and when it is there: pure functions.
//
// The skill, 0 to 1, follows the people around (judge). It never touches the
// rules of the game, only how well a bot decides and how fast it notices:
// patience with investments, losses it accepts, fleets kept safe, time away.
import { PATIENCE } from "./bot.js";
import { between, randomFrom } from "./random.js";

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;

const LEAST = 0.15;
const MOST = 0.95;
/** Who is as good as this keeps its fleet out of reach while it is away. */
export const CAREFUL = 0.65;
/** Who is as good as this wakes up for an attack. */
export const LIGHT_SLEEPER = 0.85;

/** A bot's skill; before it was ever judged, one of its own around the middle. */
export const skillOf = (id, bot) => bot?.skill ?? 0.35 + 0.3 * randomFrom(`${id}:skill`)();

// --- What it does to decisions -------------------------------------------------------

/** How long a mine may take to pay for itself (rules/bot.js), judged more or less well. */
export const patienceOf = (skill, random) =>
    PATIENCE * skill * (1 + (random() * 2 - 1) * (0.03 + 0.35 * (1 - skill)));

/** Whether it lets a turn pass without an order. */
export const dawdles = (skill, random) => random() > 0.55 + 0.45 * skill;

/** Multiplies the time between two visits. */
export const absence = (skill) => 1.3 - 0.6 * skill;

/** Multiplies how likely a fleet is sent out. */
export const drive = (skill) => 0.6 + 0.8 * skill;

/**
 * When a bot notices a fleet that sets out against it, or 0 if it does not. A
 * share of the flight, so that it is fair at every speed of the universe.
 */
export function noticesAt({ departedAt, flightMs }, skill, random) {
    if (random() > 0.3 + 0.7 * skill) return 0;
    return Math.round(departedAt + flightMs * (0.75 - 0.5 * skill + 0.2 * random()));
}

/**
 * Whether the units of a planet are enough against an attacker. A defender does
 * not see which ships come, only whose; the ranking says what their owner has
 * in all. Both in resources.
 */
export const stands = (own, theirs) => own >= 0.8 * theirs;

// --- Sleep -------------------------------------------------------------------------------

/**
 * When the night a bot sleeps through is over, or 0 while it is awake. It goes
 * to bed at about `bedtime` (hour, UTC), never to the minute.
 */
export function asleepUntil(id, bedtime, hours, now) {
    if (hours <= 0) return 0;
    const evening = Math.floor((now - bedtime * HOUR) / DAY) * DAY + bedtime * HOUR;
    const from = evening + between(randomFrom(`${id}:${evening}`), 0, 45) * MINUTE;
    const until = from + hours * HOUR;
    return now >= from && now < until ? until : 0;
}

// --- Difficulty --------------------------------------------------------------------------

/** How often a bot is judged, in ms: every five hours of the universe, but not all the time. */
export const judgedEvery = ({ economySpeed }) => Math.max(HOUR / 2, (5 * HOUR) / economySpeed);

const middle = (values) => {
    const sorted = values.toSorted((a, b) => a - b);
    const half = sorted.length >> 1;
    return sorted.length % 2 ? sorted[half] : (sorted[half - 1] + sorted[half]) / 2;
};

/** The points in the middle of the active people near a bot, or null without any. */
export const rivalsOf = (people) =>
    people.length === 0
        ? null
        : {
              total: middle(people.map(({ total }) => total)),
              military: middle(people.map(({ military }) => military)),
          };

/**
 * The skill after a look at the `rivals`, whose points were `before` last time. It
 * rises while people are ahead, and falls faster when they are behind or have
 * just lost a good part of their fleet.
 */
export function judge(skill, { own, rivals, before }) {
    if (!rivals) return skill;
    const crashed = before?.military >= 30 && rivals.military < 0.7 * before.military;
    let step = 0;
    if (crashed) step = -0.08;
    else if (rivals.total < 0.8 * own) step = -0.05;
    else if (rivals.total > 1.25 * own) step = 0.04;
    return Math.round(Math.min(MOST, Math.max(LEAST, skill + step)) * 100) / 100;
}
