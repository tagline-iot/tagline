// Minimal WebSocket client for testing streams (Node 22+ has WebSocket built in).
//   node ws-client.mjs 'ws://127.0.0.1:9080/stream/acme/chat?token=...'
// Prints every event received; each line typed on stdin is sent as a message.
import { createInterface } from "node:readline";

const url = process.argv[2];
if (!url) {
    console.error("usage: node ws-client.mjs <ws-url>");
    process.exit(2);
}
const ws = new WebSocket(url);
ws.onopen = () => console.error(`connected to ${url.replace(/token=[^&]+/, "token=…")}`);
ws.onmessage = (m) => console.log(m.data);
ws.onerror = (e) => console.error("error:", e.message ?? e.type);
ws.onclose = (e) => {
    console.error(`closed: ${e.code} ${e.reason}`);
    process.exit(0);
};
const input = createInterface({ input: process.stdin });
input.on("line", (line) => {
    if (line.trim() && ws.readyState === WebSocket.OPEN) ws.send(line);
});
input.on("close", () => setTimeout(() => ws.close(1000), 1500));
