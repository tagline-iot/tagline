// Stream trigger: WebSocket clients on the "chat" channel invoke this function.
// event = {channel, connectionId, kind: "message"|"connect"|"disconnect", message?, receivedAtMs}
// "stream:chat@<connectionId>" answers one client; "stream:chat" reaches everyone.
import { publish } from "tagline:events";

export async function handler(event) {
    const me = `stream:chat@${event.connectionId}`;
    switch (event.kind) {
        case "connect":
            await publish(me, "welcome", { connectionId: event.connectionId });
            await publish("stream:chat", "joined", { who: event.connectionId });
            break;
        case "disconnect":
            await publish("stream:chat", "left", { who: event.connectionId });
            break;
        case "message":
            await publish(me, "ack", { received: event.message });
            await publish("stream:chat", "said", {
                who: event.connectionId,
                message: event.message,
            });
            break;
    }
}
