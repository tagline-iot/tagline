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

test("a confirmed uplink is acknowledged in RX1, and data still arrives", async () => {
    await Bun.sleep(3_000); // The last frame is still on the air.
    for (const tmst of [5_000_000, 9_000_000]) {
        lns.hear(NEAR, tmst, lns.uplink("valve", { confirmed: true }));
        expect(await lns.frame("valve")).toMatchObject({ gateway: NEAR, ack: true, authentic: true, text: "", txpk: { tmst: tmst + 1_000_000 } });
        await Bun.sleep(2_000);
    }
    await lns.enqueue("valve", "after");
    expect(await lns.frame("valve", 5_000)).toMatchObject({ ack: false, text: "after", txpk: { imme: true } });
    expect(await lns.outcome("valve")).toMatchObject({ status: "accepted" });
}, 25_000);

test("a confirmed uplink sent again is acknowledged again", async () => {
    await Bun.sleep(3_000);
    const phy = lns.uplink("valve", { confirmed: true });
    for (const tmst of [12_000_000, 15_000_000]) {
        lns.hear(NEAR, tmst, phy);
        expect(await lns.frame("valve")).toMatchObject({ ack: true, text: "", txpk: { tmst: tmst + 1_000_000 } });
        await Bun.sleep(2_500);
    }
}, 20_000);

test("data queued during an uplink follows the answer", async () => {
    await Bun.sleep(3_000);
    lns.hear(NEAR, 20_000_000, lns.uplink("valve", { confirmed: true }));
    await Bun.sleep(400);
    await lns.enqueue("valve", "next");
    expect(await lns.frame("valve")).toMatchObject({ ack: true, text: "" });
    expect(await lns.frame("valve", 10_000)).toMatchObject({ ack: false, text: "next", txpk: { imme: true } });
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
    expect(lns.ignored).toEqual([]);
    const stopped = await lns.stop();
    lns = null;
    expect(stopped).toEqual({ code: 0, leaks: [] });
}, 15_000);
