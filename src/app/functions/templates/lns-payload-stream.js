// HTTP adapter for one decoded LNS application.uplink Event. The LNS event
// relay invokes this function with its event JSON; the function projects
// schema paths to metric names and publishes one point to the tenant stream.
import { metricPoint } from "tagline:lns";
import { publish } from "tagline:events";

const metricPaths = Object.freeze({
    temperature: "temperature",
    humidity: "humidity",
    weight: "weight",
});

export async function handler(event) {
    const point = metricPoint(event, metricPaths);
    if (!point) return { published: false, reason: "no_decoded_payload" };
    await publish("stream:lns-payload", "point", point);
    return { published: true, deviceEui: point.deviceEui, eventId: point.eventId };
}
