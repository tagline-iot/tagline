// Class B downlinks: they go out at a GPS time, in a ping slot.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { NEAR, Simulator, until } from "./simulator.js";

// A frame is given to the gateway 3 seconds before its slot, and nothing is
// answered in RX1 until that has passed.
const slotPassed = () => Bun.sleep(4_000);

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

/** The last planned transmission. Class B times are GPS times. */
const slot = () =>
    lns.db.query("SELECT gps_time_us/1000 + 315964800000 - 18000 AS at, status FROM downlink_attempts ORDER BY id DESC LIMIT 1").get();

/** Queues data for the meter until its slot is at least 6 seconds ahead. */
const plan = async (text) => {
    for (;;) {
        await lns.enqueue("meter", text);
        const planned = await until("a planned slot", () => (lns.attempt(lns.devices.meter)?.status ? slot() : null));
        if (planned.at - Date.now() >= 6_000) return;
        await lns.frame("meter", 20_000);
        await lns.outcome("meter");
    }
};

test("a confirmed uplink is acknowledged in RX1, and data still arrives", async () => {
    await slotPassed();
    lns.hear(NEAR, 30_000_000, lns.uplink("sensor", { confirmed: true, classB: true }));
    expect(await lns.frame("sensor")).toMatchObject({ ack: true, authentic: true, text: "", txpk: { tmst: 31_000_000 } });
    await Bun.sleep(2_000);
    await lns.enqueue("sensor", "after");
    expect(await lns.frame("sensor", 20_000)).toMatchObject({ ack: false, text: "after" });
    expect(await lns.outcome("sensor")).toMatchObject({ status: "accepted" });
}, 40_000);

test("an answer in RX1 takes over data planned for a later slot", async () => {
    await slotPassed();
    await plan("sooner");
    lns.hear(NEAR, 40_000_000, lns.uplink("meter", { confirmed: true, classB: true }));
    expect(await lns.frame("meter")).toMatchObject({ ack: true, authentic: true, text: "sooner", txpk: { tmst: 41_000_000 } });
    expect(await lns.outcome("meter")).toMatchObject({ queue: "acknowledged", status: "accepted" });
}, 90_000);

test("an uplink with nothing to answer leaves the slot planned", async () => {
    await plan("slot");
    lns.hear(NEAR, 50_000_000, lns.uplink("meter", { classB: true }));
    const frame = await lns.frame("meter", 20_000);
    expect(frame).toMatchObject({ ack: false, text: "slot" });
    expect(frame.txpk.tmms).toBeInteger();
    expect(await lns.outcome("meter")).toMatchObject({ status: "accepted" });
}, 90_000);

test("the device gets the time and the ping slots it asks for", async () => {
    await slotPassed();
    // DeviceTimeReq, then PingSlotInfoReq with a periodicity of 3.
    lns.hear(NEAR, 60_000_000, lns.uplink("meter", { classB: true, options: "0d1003" }));
    const frame = await lns.frame("meter");
    expect(frame).toMatchObject({ authentic: true, txpk: { tmst: 61_000_000 } });
    expect(frame.options).toMatch(/^0d.{10}10$/);
    const now = Date.now() - 315964800000 + 18000;
    expect(Math.abs(Buffer.from(frame.options, "hex").readUInt32LE(1) * 1000 - now)).toBeLessThan(5_000);
    const periodicity = () => lns.db.query("SELECT ping_slot_periodicity AS value FROM device_class_b_state WHERE activation_id=2").get().value;
    expect(periodicity()).toBe(3);
    lns.hear(NEAR, 64_000_000, lns.uplink("meter", { classB: true }));
    await Bun.sleep(1_500);
    expect(periodicity()).toBe(3);
}, 20_000);

test("a restart does not wait for the slot, nor lose it", async () => {
    await plan("later");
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
    expect(lns.ignored).toEqual([]);
    const stopped = await lns.stop();
    lns = null;
    expect(stopped).toEqual({ code: 0, leaks: [] });
}, 15_000);
