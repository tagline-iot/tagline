// Class A downlinks: they answer an uplink in its first receive window.
import { afterAll, beforeAll, beforeEach, expect, test } from "bun:test";
import { FAR, NEAR, Simulator, UNREACHABLE } from "./simulator.js";

let lns;
beforeAll(async () => {
    lns = await Simulator.start({ first: "A", second: "A", remote: "A" });
}, 30_000);
afterAll(() => lns?.stop());
// The answer to the last uplink is on the air one second after it, and keeps
// the gateway busy until then.
beforeEach(() => Bun.sleep(1_500));

test("a confirmed uplink is acknowledged one second later", async () => {
    lns.hear(NEAR, 1_000_000, lns.uplink("first", { confirmed: true }));
    expect(await lns.frame("first")).toMatchObject({ gateway: NEAR, ack: true, authentic: true, txpk: { tmst: 2_000_000 } });
    expect(await lns.outcome("first")).toMatchObject({ queue: "acknowledged", status: "accepted" });
}, 15_000);

test("queued data goes out after the next uplink", async () => {
    lns.queue("first", "hello");
    lns.hear(NEAR, 5_000_000, lns.uplink("first"));
    expect(await lns.frame("first")).toMatchObject({ ack: false, authentic: true, text: "hello" });
    expect(await lns.outcome("first")).toMatchObject({ queue: "acknowledged", status: "accepted" });
}, 15_000);

test("a frame the gateway refuses is recorded as rejected", async () => {
    lns.answer = "TOO_LATE";
    lns.hear(NEAR, 9_000_000, lns.uplink("first", { confirmed: true }));
    await lns.frame("first");
    expect(await lns.outcome("first")).toMatchObject({ queue: "failed", status: "rejected", code: "TOO_LATE" });
    lns.answer = "NONE";
}, 15_000);

test("a busy gateway leaves the answer to the second one", async () => {
    const [first, second] = [lns.uplink("first", { confirmed: true }), lns.uplink("second", { confirmed: true })];
    lns.hear(NEAR, 13_000_000, first);
    lns.hear(NEAR, 13_000_000, second);
    lns.hear(FAR, 13_000_000, second, -90);
    expect(await lns.frame("first")).toMatchObject({ gateway: NEAR });
    expect(await lns.frame("second")).toMatchObject({ gateway: FAR });
    expect(await lns.outcome("second")).toMatchObject({ status: "accepted", gateway: FAR });
}, 15_000);

test("an unreachable gateway ends the downlink", async () => {
    lns.hear(UNREACHABLE, 1_000_000, lns.uplink("remote", { confirmed: true }));
    expect(await lns.outcome("remote")).toMatchObject({ queue: "failed", status: "rejected" });
}, 15_000);

test("the server stops cleanly", async () => {
    expect(lns.frames).toEqual([]);
    expect(lns.ignored).toEqual([]);
    const stopped = await lns.stop();
    lns = null;
    expect(stopped).toEqual({ code: 0, leaks: [] });
}, 15_000);
