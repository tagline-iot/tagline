// Class C downlinks: the device always listens, so they go out at once.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { NEAR, Simulator, UNREACHABLE } from "./simulator.js";

let lns;
beforeAll(async () => {
    lns = await Simulator.start({ valve: "C", remote: "C" });
}, 30_000);
afterAll(() => lns?.stop());

test("queued data is recorded as handed over, then sent at once", async () => {
    lns.queue("valve", "now");
    lns.hear(NEAR, 1_000_000, lns.uplink("valve"));
    expect(await lns.frame("valve")).toMatchObject({ authentic: true, text: "now", stored: "submitted", txpk: { imme: true } });
    expect(await lns.outcome("valve")).toMatchObject({ queue: "acknowledged", status: "accepted" });
}, 15_000);

test("the next one follows once the first is off the air", async () => {
    await Bun.sleep(4_000);
    lns.queue("valve", "again");
    lns.hear(NEAR, 6_000_000, lns.uplink("valve"));
    expect(await lns.frame("valve")).toMatchObject({ text: "again", stored: "submitted" });
    expect(await lns.outcome("valve")).toMatchObject({ status: "accepted" });
}, 15_000);

test("an unreachable gateway ends the downlink", async () => {
    lns.queue("remote", "lost");
    lns.hear(UNREACHABLE, 1_000_000, lns.uplink("remote"));
    expect(await lns.outcome("remote")).toMatchObject({ queue: "failed", status: "rejected", code: "SEND_FAILED" });
}, 15_000);

test("the server stops cleanly", async () => {
    expect(lns.frames).toEqual([]);
    const stopped = await lns.stop();
    lns = null;
    expect(stopped).toEqual({ code: 0, leaks: [] });
}, 15_000);
