// Schedule trigger (--every <seconds>): event = {scheduledAtMs, everySeconds}.
// Publishes a numeric point to the "metrics" stream, which the dashboard charts.
import { kv } from "tagline:data";
import { publish } from "tagline:events";

export async function handler(event) {
    const beats = await kv.increment("heartbeats", 1);
    await publish("stream:metrics", "point", { beats, lagMs: Date.now() - event.scheduledAtMs });
}
