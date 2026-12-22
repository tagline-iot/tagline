// HTTP adapter for one decoded LNS application.uplink Event. The LNS event
// relay invokes this function with its event JSON; the function projects
// schema paths to metric names and publishes one point to the tenant stream.
import { isUplinkEvent, metricPoint } from "tagline:lns";
import { publish } from "tagline:events";
import { kv } from "tagline:data";

const defaultMetricPaths = Object.freeze({
    // Schema path plus byte layout from acme.pigeon-sensor v1. The SDK uses
    // decoded leaves when supplied, and this layout for raw RPC uplinks.
    temperature: {
        path: "temperature_c",
        offset: 3,
        width: 2,
        signed: true,
        scale: 0.01,
        unit: "Cel",
    },
    humidity: { path: "humidity_percent", offset: 20, width: 2, scale: 0.01, unit: "%" },
    weight: { path: "weight_g", offset: 16, width: 4, unit: "g" },
});

export async function handler(event) {
    if (!isUplinkEvent(event)) return { published: false, reason: "not_an_uplink" };
    const metricPaths = (await kv.get("lns-payload-mapping")) ?? defaultMetricPaths;
    const point = metricPoint(event, metricPaths);
    if (!point) return { published: false, reason: "no_decoded_payload" };
    await publish("stream:lns-payload", "point", point);
    return { published: true, deviceEui: point.deviceEui, eventId: point.eventId };
}
