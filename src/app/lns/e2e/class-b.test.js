// Class B downlinks: they go out at a GPS time, in a ping slot.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { NEAR, Simulator, until } from "./simulator.js";

let lns;
beforeAll(async () => {
    lns = await Simulator.start({ sensor: "B", meter: { class: "B", periodicity: 4 } });
    // A device is in Class B once an uplink says so.
    lns.hear(NEAR, 1_000_000, lns.uplink("sensor", { classB: true }));
    lns.hear(NEAR, 1_500_000, lns.uplink("meter", { classB: true }));
    await Bun.sleep(3_000);
}, 30_000);
afterAll(() => lns?.stop());

test("queued data goes out in a ping slot", async () => {
    await lns.enqueue("sensor", "slot");
    const frame = await lns.frame("sensor", 20_000);
    expect(frame).toMatchObject({ gateway: NEAR, authentic: true, text: "slot", stored: "submitted" });
    expect(frame.txpk.tmms).toBeInteger();
    expect(await lns.outcome("sensor")).toMatchObject({ queue: "acknowledged", status: "accepted" });
}, 30_000);

test("downlinks queued together go out in slots of their own", async () => {
    await lns.enqueue("sensor", "one");
    await lns.enqueue("sensor", "two");
    const first = await lns.frame("sensor", 20_000);
    const second = await lns.frame("sensor", 20_000);
    expect([first.text, second.text]).toEqual(["one", "two"]);
    expect(second.txpk.tmms).toBeGreaterThan(first.txpk.tmms);
    expect(await lns.outcome("sensor")).toMatchObject({ status: "accepted" });
}, 50_000);

test("a restart does not wait for the slot, nor lose it", async () => {
    // Restart with a slot planned at least 6 seconds ahead.
    const slot = () =>
        lns.db.query("SELECT gps_time_us/1000 + 315964800000 - 18000 AS at, status FROM downlink_attempts ORDER BY id DESC LIMIT 1").get();
    let planned;
    do {
        await lns.enqueue("meter", "later");
        planned = await until("a planned slot", () => (lns.attempt(lns.devices.meter)?.status ? slot() : null));
        if (planned.at - Date.now() < 6_000) await lns.frame("meter", 20_000).then(() => lns.outcome("meter"));
        else break;
    } while (true);
    const before = Date.now();
    expect(await lns.halt()).toEqual({ code: 0, leaks: [] });
    expect(Date.now() - before).toBeLessThan(3_000);
    expect(slot().status).toBe("planned");
    await lns.boot();
    expect(await lns.frame("meter", 20_000)).toMatchObject({ text: "later", authentic: true, stored: "submitted" });
    expect(await lns.outcome("meter")).toMatchObject({ status: "accepted" });
}, 90_000);

test("the server stops cleanly", async () => {
    expect(lns.frames).toEqual([]);
    const stopped = await lns.stop();
    lns = null;
    expect(stopped).toEqual({ code: 0, leaks: [] });
}, 15_000);
