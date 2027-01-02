// Schedule trigger, every 5 seconds: lets the computer players whose time has
// come take their turn (world/bots/turn.js). Few at a time: an invocation may send
// only so many events, and the next one follows soon.
import { transaction } from "tagline:data";
import { log } from "tagline:log";
import { phaseOf } from "../rules/rounds.js";
import { pushedFrom } from "../views/pushed.js";
import { dueBots, takeTurn } from "../world/bots/turn.js";
import { roundOf } from "../world/rounds.js";

const TURNS = 5;

export async function handler(event, context) {
    const show = pushedFrom(context);
    const done = [];
    // They rest until the round opens, and after its end.
    if (phaseOf(transaction(roundOf), Date.now()) !== "running") return done;
    for (let turn = 0; turn < TURNS; turn += 1) {
        const now = Date.now();
        const [id] = await dueBots(now);
        if (!id) break;
        try {
            done.push(`${id}: ${await takeTurn(id, { now, show })}`);
        } catch (error) {
            // One that fails does not hold back the others: its next turn is set.
            log.error(`turn of ${id} failed: ${error.message}`, { stack: error.stack });
        }
    }
    return done;
}
