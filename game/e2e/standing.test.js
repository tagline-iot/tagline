// Standing orders: fleets that are sent again and again by the schedule.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { until } from "./server.js";
import {
    failures,
    fleet,
    missionsOf,
    planetOf,
    playerOf,
    reportsOf,
    rich,
    useServer,
    world,
} from "./support.js";

useServer();

const ordersOf = async ({ id }) =>
    (await world.server.all("game_orders")).filter(({ data }) => data.ownerId === id);
const sent = (one, count) =>
    until(async () => (await ordersOf(one))[0]?.data.flights >= count, {
        seconds: 60,
        what: `flight ${count}`,
    });
const change = (one, id, what) => one.mustOrder("standing", { id, what });

test("a transport leaves whenever ships and resources are there", async () => {
    const ann = await rich("Ann");
    const bob = await rich("Bob");
    // No mines: only what the test brings.
    const stock = (metal, units) =>
        world.server.admin("PATCH", `/api/data/game/game_planets/${ann.planet}`, {
            buildings: { metal_mine: 0, crystal_mine: 0, solar_plant: 0 },
            resources: { metal, crystal: 0, deuterium: 100000 },
            units,
            updatedAt: Date.now() + 3_600_000,
        });
    await stock(1000, { small_cargo: 0 });
    const before = (await planetOf(bob)).resources.metal;
    const fields = { "cargo.metal": 8000, "keep.metal": 500 };
    await ann.mustOrder("repeat", fleet("transport", bob.planet, { small_cargo: 2 }, fields));
    const waiting = () => ann.get(`/p/${ann.planet}/parts/orders`);
    assert.match((await waiting()).text, /Waits until the planet has 2 Small cargo/);
    await stock(8400, { small_cargo: 2 });
    assert.match((await waiting()).text, /Waits until the planet has 8,500 metal/);
    await Bun.sleep(6000);
    assert.equal((await ordersOf(ann))[0].data.flights, 0);

    await stock(17000, { small_cargo: 2 });
    await sent(ann, 2);
    await until(async () => (await playerOf(ann)).fleets === 0, { what: "the ships to be back" });
    const [{ data }] = await ordersOf(ann);
    assert.equal(data.flights, 2);
    assert.equal(Math.floor((await planetOf(ann)).resources.metal), 1000);
    assert.ok((await planetOf(bob)).resources.metal >= before + 16000);
    // Routine is no news to the sender, but to who gets it.
    const kinds = async (one) => (await reportsOf(one)).map((report) => report.data.kind);
    assert.deepEqual(await kinds(ann), ["welcome"]);
    assert.equal((await kinds(bob)).filter((kind) => kind === "transport").length, 2);
    for (const one of [ann, bob]) one.close();
});

test("one that makes no sense is refused, and the form keeps what was filled in", async () => {
    const cat = await rich("Cat", { small_cargo: 5 });
    const bad = await cat.order("repeat", fleet("transport", "1:1:1", { small_cargo: 3 }));
    assert.equal(bad.status, 422);
    assert.match(cat.error(bad), /what to transport/);
    assert.match(bad.text, /name="ship.small_cargo"\s+value="3"/);
    const own = await cat.order("repeat", fleet("attack", cat.planet, { small_cargo: 3 }));
    assert.match(cat.error(own), /itself/);
    const nothing = await cat.order("repeat", fleet("attack", "3:400:1", { small_cargo: 3 }));
    assert.match(cat.error(nothing), /nothing to attack/);
    assert.deepEqual(await ordersOf(cat), []);
    cat.close();
});

test("attacks go on while they are won, and stop when one is not", async () => {
    const dan = await rich("Dan", { cruiser: 50 });
    const eve = await rich("Eve");
    await dan.mustOrder("repeat", fleet("attack", eve.planet, { cruiser: 20 }));
    await sent(dan, 2);
    assert.ok((await missionsOf(dan)).length <= 1, "one fleet at a time");
    await world.server.patch("game_planets", eve.planet, { units: { plasma_turret: 300 } });
    const [{ id, data }] = await until(
        async () => {
            const orders = await ordersOf(dan);
            return orders[0].data.nextAt === 0 && orders;
        },
        { seconds: 60, what: "the order to be paused" },
    );
    assert.match(data.problem, /not won/);
    const reports = await reportsOf(dan);
    assert.ok(reports.some((report) => report.data.kind === "orders"));

    // Only who gave it can change it.
    assert.equal((await eve.order("standing", { id, what: "delete" })).status, 422);
    await change(dan, id, "delete");
    assert.deepEqual(await ordersOf(dan), []);
    for (const one of [dan, eve]) one.close();
});

test("a recall pauses it, and so does a new owner of the target", async () => {
    await world.server.patch("game_settings", "universe", { fleetSpeed: 200 });
    const fay = await rich("Fay", { small_cargo: 5 });
    const gus = await rich("Gus");
    const cargo = { "cargo.metal": 100 };
    await fay.mustOrder("repeat", fleet("transport", gus.planet, { small_cargo: 1 }, cargo));
    await sent(fay, 1);
    const [mission] = await missionsOf(fay);
    const back = await fay.mustOrder("recall", { mission: mission.id });
    assert.match(back.text, /standing order is paused/);
    const [{ id, data }] = await ordersOf(fay);
    assert.equal(data.nextAt, 0);

    await change(fay, id, "resume");
    await world.server.patch("game_planets", gus.planet, { ownerId: "pirates" });
    await until(async () => /somebody else/.test((await ordersOf(fay))[0].data.problem), {
        seconds: 60,
        what: "the order to be paused",
    });
    assert.equal((await ordersOf(fay))[0].data.flights, 1);
    for (const one of [fay, gus]) one.close();
});

test("nothing failed on the way", async () => {
    assert.deepEqual(await failures(), []);
    assert.doesNotMatch(world.server.log(), /standing order .* failed/);
});
