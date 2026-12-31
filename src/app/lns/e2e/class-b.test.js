// Class B downlinks: they go out at a GPS time, in a ping slot.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { NEAR, Simulator } from "./simulator.js";

let lns;
beforeAll(async () => {
    lns = await Simulator.start({ sensor: "B" });
}, 30_000);
afterAll(() => lns?.stop());

test("queued data goes out in a ping slot", async () => {
    lns.queue("sensor", "slot");
    lns.hear(NEAR, 1_000_000, lns.uplink("sensor", { classB: true }));
    const frame = await lns.frame("sensor", 20_000);
    expect(frame).toMatchObject({ gateway: NEAR, authentic: true, text: "slot", stored: "submitted" });
    expect(frame.txpk.tmms).toBeInteger();
    expect(await lns.outcome("sensor")).toMatchObject({ queue: "acknowledged", status: "accepted" });
}, 30_000);

test("the server stops cleanly", async () => {
    const stopped = await lns.stop();
    lns = null;
    expect(stopped).toEqual({ code: 0, leaks: [] });
}, 15_000);
