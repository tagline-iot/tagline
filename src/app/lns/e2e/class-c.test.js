// Class C downlinks: the device always listens, so they need no uplink.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { NEAR, Simulator, UNREACHABLE } from "./simulator.js";

let lns;
beforeAll(async () => {
    lns = await Simulator.start({ valve: "C", remote: "C" });
    // A device takes downlinks once it has been heard in its session.
    lns.hear(NEAR, 1_000_000, lns.uplink("valve"));
    lns.hear(UNREACHABLE, 1_000_000, lns.uplink("remote"));
    await Bun.sleep(3_000);
}, 30_000);
afterAll(() => lns?.stop());

test("a downlink is sent when it is queued", async () => {
    await lns.enqueue("valve", "now");
    expect(await lns.frame("valve", 2_000)).toMatchObject({ gateway: NEAR, authentic: true, text: "now", stored: "submitted", txpk: { imme: true } });
    expect(await lns.outcome("valve")).toMatchObject({ queue: "acknowledged", status: "accepted" });
}, 15_000);

test("downlinks queued together go out one after the other", async () => {
    await lns.enqueue("valve", "one");
    await lns.enqueue("valve", "two");
    expect(await lns.frame("valve", 10_000)).toMatchObject({ text: "one" });
    expect(await lns.frame("valve", 10_000)).toMatchObject({ text: "two" });
    expect(await lns.outcome("valve")).toMatchObject({ status: "accepted" });
}, 25_000);

test("a downlink waits for its gateway to connect", async () => {
    await lns.enqueue("remote", "wait");
    await Bun.sleep(1_500);
    expect(lns.attempt(lns.devices.remote)).toMatchObject({ queue: "queued", status: null });
    lns.reconnect();
    expect(await lns.frame("remote")).toMatchObject({ gateway: UNREACHABLE, text: "wait" });
    expect(await lns.outcome("remote")).toMatchObject({ status: "accepted" });
}, 15_000);

test("a downlink left in the queue is sent after a restart", async () => {
    expect(await lns.halt()).toEqual({ code: 0, leaks: [] });
    lns.queue("valve", "kept");
    await lns.boot();
    expect(await lns.frame("valve", 10_000)).toMatchObject({ text: "kept", authentic: true });
    expect(await lns.outcome("valve")).toMatchObject({ status: "accepted" });
}, 30_000);

test("the server stops cleanly", async () => {
    expect(lns.frames).toEqual([]);
    const stopped = await lns.stop();
    lns = null;
    expect(stopped).toEqual({ code: 0, leaks: [] });
}, 15_000);
