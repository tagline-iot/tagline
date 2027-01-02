// Opens rounds. deploy.sh calls it with the admin login, again and again
// until it answers `done`: a large world takes several calls to clear.
//
//   { "opensAt": 1767225600000 }            when a new universe opens; now without it
//   { "begin": true, "opensAt": ... }       clears the world and prepares the next round,
//                                           if the last one is over
//   { "begin": true, "abandon": true }      ... even if nobody has won it
//
// Accounts, settings and the hall of fame stay; everything else goes. Until
// the last document is gone the round is "preparing": nobody can sign up or
// give orders, so nothing of the new world is lost to the clearing.
import { db, transaction } from "tagline:data";
import { log } from "tagline:log";
import { phaseOf } from "../rules/rounds.js";
import { FIRST, isRecorded, recordRound, roundOf, saveRound } from "../world/rounds.js";
import {
    ACCOUNTS,
    ALLIANCES,
    BATTLES,
    BOTS,
    CHATS,
    DEBRIS,
    INBOX,
    MAP,
    MESSAGES,
    MISSIONS,
    OFFERS,
    ORDERS,
    PLANETS,
    PLAYERS,
    PRESENCE,
    RANKINGS,
    read,
    REPORTS,
    ROUNDS,
    SETTINGS,
} from "../world/store.js";

// Fleets first: those in the air then find nothing to arrive for.
const WORLD = [
    ORDERS,
    MISSIONS,
    BATTLES,
    OFFERS,
    ALLIANCES,
    BOTS,
    PLAYERS,
    PLANETS,
    MAP,
    DEBRIS,
    REPORTS,
    INBOX,
    PRESENCE,
    MESSAGES,
    CHATS,
    RANKINGS,
];
const BATCH = 100;
const BATCHES = 5;

const no = (error) => ({ statusCode: 409, body: { error } });

/** Deletes some of the old world; returns whether nothing is left. */
async function clear() {
    let batches = 0;
    for (const collection of WORLD) {
        for (;;) {
            const { docs } = await db.query(collection, { limit: BATCH });
            if (docs.length === 0) break;
            if (batches === BATCHES) return false;
            batches += 1;
            transaction((tx) => {
                for (const { id, data } of docs) {
                    // Accounts from before they had the name as it was written.
                    if (collection === PLAYERS && read(tx, ACCOUNTS, id))
                        tx.db.update(ACCOUNTS, id, { name: data.name });
                    tx.db.delete(collection, id);
                }
            });
        }
    }
    return true;
}

export async function handler({ opensAt = null, begin = false, abandon = false } = {}) {
    if (opensAt !== null && !(Number.isSafeInteger(opensAt) && opensAt > 0))
        return { statusCode: 400, body: { error: "opensAt is a time in ms" } };
    const now = Date.now();
    const round = transaction(roundOf);
    const phase = phaseOf(round, now);

    if (!begin && phase !== "preparing") {
        const isNew = transaction(
            (tx) => !read(tx, ROUNDS, "current") && !read(tx, SETTINGS, "homes"),
        );
        if (isNew) transaction((tx) => saveRound(tx, { ...FIRST, opensAt: opensAt ?? now }));
        else if (opensAt !== null)
            return no("this round has its opening time already; begin a new one to set another");
        return { statusCode: 200, body: { done: true } };
    }

    if (phase !== "preparing") {
        if (phase !== "over" && !abandon) return no("nobody has won this round yet");
        const { players = [] } = (await db.get(RANKINGS, "current"))?.data ?? {};
        const tag = round.winner?.alliance;
        const alliance = tag ? (await db.get(ALLIANCES, tag))?.data : null;
        const { docs } = await db.query(BOTS, { limit: BATCH });
        transaction((tx) => {
            if (!isRecorded(tx, round)) recordRound(tx, { round, players, alliance, now });
            const bots = docs.filter(({ data }) => data.playing).length;
            const number = round.number + 1;
            saveRound(tx, { ...FIRST, number, opensAt: opensAt ?? 0, bots, preparing: true });
        });
    }
    if (!(await clear())) return { statusCode: 200, body: { done: false } };
    transaction((tx) => {
        const next = roundOf(tx);
        if (read(tx, SETTINGS, "homes")) tx.db.delete(SETTINGS, "homes");
        saveRound(tx, { ...next, preparing: false, opensAt: next.opensAt || now });
        log.info(`round ${next.number} is ready`);
    });
    return { statusCode: 200, body: { done: true } };
}
