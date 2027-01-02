// Schedule trigger, every 5 seconds: sends the fleets of standing orders whose
// planet has what they need (world/standing.js).
import { transaction } from "tagline:data";
import { log } from "tagline:log";
import { phaseOf } from "../rules/rounds.js";
import { pushedFrom } from "../views/pushed.js";
import { roundOf } from "../world/rounds.js";
import { carryOut, dueOrders } from "../world/standing.js";

// So many are looked at; each costs one transaction.
const LOOKS = 50;
// An invocation publishes at most 64 events, and a launch or pause several.
const DONE = 5;

export async function handler(event, context) {
    const now = Date.now();
    const show = pushedFrom(context);
    const done = { sent: 0, paused: 0 };
    if (phaseOf(transaction(roundOf), now) !== "running") return done;
    for (const id of await dueOrders(now, LOOKS)) {
        try {
            const what = carryOut(id, { now, show });
            if (what) done[what] += 1;
        } catch (error) {
            // It does not hold back the others.
            log.error(`standing order ${id} failed: ${error.message}`, { stack: error.stack });
        }
        if (done.sent + done.paused >= DONE) break;
    }
    return done;
}
