// A computer player reads its reports and messages, and talks.
import { db, transaction } from "tagline:data";
import { CHARACTERS, line, topicOf } from "../../rules/bot.js";
import { Message, MessageToast } from "../../views/chat.js";
import { conversationsOf, markRead, roomOf, say } from "../chat.js";
import { negotiate } from "../diplomacy.js";
import { playerNow } from "../players.js";
import { BATTLES, BOTS, MESSAGES } from "../store.js";
import { ALL, everyone, firstOf, MINUTE, ownReports } from "./common.js";

/** Says something to `to`, or to everyone; there, bots do not fill the room. */
export function speak({ id, player, now, random }, topic, { to, words, after } = {}) {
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

/**
 * Reads the battle reports that are new: remembers who attacked, and talks
 * about it. `wronged` when a person did.
 */
export async function readReports(turn) {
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

/** Answers one message: a private one, or one to everyone that names the bot. */
export async function answer(turn) {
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
