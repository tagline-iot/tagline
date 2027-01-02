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
import { CHARACTERS } from "../../rules/bot.js";
import {
    absence,
    asleepUntil,
    CAREFUL,
    dawdles,
    drive,
    LIGHT_SLEEPER,
    skillOf,
} from "../../rules/habits.js";
import { between, randomFrom } from "../../rules/random.js";
import { MOST_BOTS } from "../../rules/settings.js";
import { chooseIdentity, playerIdOf, playerNow } from "../players.js";
import { BOTS, read, universeOf } from "../store.js";
import { assess } from "./assess.js";
import { ALL, MINUTE } from "./common.js";
import { keepSafe, react } from "./danger.js";
import { decide, standBy, trade } from "./friends.js";
import { manage } from "./manage.js";
import { sendOut } from "./raid.js";
import { bedtimeOf, NAMES, setOnline } from "./roster.js";
import { answer, readReports, speak } from "./talk.js";

const dueAt = ({ nextAt, alarmAt }) => (alarmAt > 0 ? Math.min(nextAt, alarmAt) : nextAt);

/** The bots whose turn it is, longest waiting first. */
export async function dueBots(now) {
    const { docs } = await db.query(BOTS, { limit: MOST_BOTS + 1 });
    return docs
        .filter(({ id, data }) => id !== ALL && data.playing && dueAt(data) <= now)
        .sort((a, b) => dueAt(a.data) - dueAt(b.data))
        .map(({ id }) => id);
}

/** One turn of a bot. Returns what it did; `show` makes the HTML (views/pushed.js). */
export async function takeTurn(id, { now, show }) {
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
        return { tx, id, bot, player, universe, random, wait, now, skill, alarmed, show };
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
            setOnline(tx, id, true, { now, show });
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
            setOnline(tx, id, false, { now, show });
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
