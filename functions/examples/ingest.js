// MQTT worker: receives batches from topics like sensors/<sensor>/telemetry.
// event = {worker, messages: [{topic, payload, encoding, qos, retained, receivedAtMs}]}
// Keeps the latest reading per sensor and streams each reading as a point.
import { db } from "tagline:data";
import { publish } from "tagline:events";
import { log } from "tagline:log";

export async function handler(event) {
    let stored = 0;
    for (const message of event.messages) {
        const sensor = message.topic.split("/")[1];
        let reading;
        try {
            reading = JSON.parse(message.payload);
        } catch {
            log.warn(`skipping non-JSON payload on ${message.topic}`);
            continue;
        }
        await db.set("readings", sensor, { ...reading, at: message.receivedAtMs });
        await publish("stream:metrics", "point", { [sensor]: reading.temp });
        stored += 1;
    }
    return { stored, of: event.messages.length };
}
