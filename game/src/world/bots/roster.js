// Who the computer players are, and which of them are here.
import { asleepUntil, skillOf } from "../../rules/habits.js";
import { StatusMark } from "../../views/status.js";
import { tellWorld } from "../live.js";
import { createPlayer, playerIdOf, playerNow } from "../players.js";
import { statusEvent } from "../presence.js";
import { BOTS, PLAYERS, PRESENCE, read, universeOf } from "../store.js";
import { ALL, everyone } from "./common.js";

// Name, way to play (rules/bot.js), race and character.
export const NAMES = [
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
export const bedtimeOf = (id) => (NAMES.findIndex(([name]) => playerIdOf(name) === id) * 7) % 24;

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
export function show(tx, id, online, now) {
    const all = everyone(tx);
    const others = all.online.filter((other) => other !== id);
    tx.db.set(BOTS, ALL, { ...all, online: online ? [...others, id] : others });
    const { name, face } = playerNow(tx, id, now);
    tx.db.set(PRESENCE, id, { name, face, seenAt: now });
    tellWorld(tx, statusEvent(id), String(StatusMark(online)));
    if (online) tellWorld(tx, "commanders");
}
