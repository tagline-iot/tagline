// Schedule trigger, every 5 seconds: lets the computer players whose time has
// come take their turn (world/bots.js). Few at a time: an invocation may send
// only so many events, and the next one follows soon.
import { log } from "tagline:log";
import { dueBots, mountedAt, takeTurn } from "../world/bots.js";

const TURNS = 5;

export async function handler(event, context) {
    mountedAt(context.tenant);
    const done = [];
    for (let turn = 0; turn < TURNS; turn += 1) {
        const now = Date.now();
        const [id] = await dueBots(now);
        if (!id) break;
        try {
            done.push(`${id}: ${await takeTurn(id, now)}`);
        } catch (error) {
            // One that fails does not hold back the others: its next turn is set.
            log.error(`turn of ${id} failed: ${error.message}`, { stack: error.stack });
        }
    }
    return done;
}
