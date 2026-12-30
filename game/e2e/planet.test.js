// Accounts, and what a commander does on a planet, over HTTP and SSE.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { Commander } from "./commander.js";
import { until } from "./server.js";
import { failures, fleet, planetOf, playerOf, rich, useServer, world } from "./support.js";

useServer();

test("accounts: sign up, sign in, and what is refused", async () => {
    const ada = await Commander.register(world.server, "Ada");
    assert.equal(ada.planet, "1-1-8");
    assert.match((await ada.home()).text, /Homeworld/);

    const visitor = new Commander(world.server, "Ada");
    await visitor.open("/login");
    const wrong = await visitor.post("/login", { name: "Ada", password: "not the one" });
    assert.equal(wrong.status, 422);
    assert.equal(visitor.error(wrong), "Wrong name or password.");
    const right = await visitor.post("/login", { name: "ADA", password: "correct horse" });
    assert.equal(right.status, 303);
    assert.match((await visitor.home()).text, /Homeworld/);

    for (const [name, why] of [
        ["ada", /taken/],
        ["Pirates", /taken/],
        ["1x", /starts with a letter/],
    ]) {
        const other = new Commander(world.server, name);
        await other.open("/register");
        const refused = await other.post("/register", { name, password: "correct horse" });
        assert.equal(refused.status, 422);
        assert.match(other.error(refused), why);
    }
    // Two sign-ups for one name at the same moment: one wins.
    const twins = await Promise.all(
        [1, 2, 3, 4].map(async () => {
            const twin = new Commander(world.server, "Twin");
            await twin.open("/register");
            const who = { race: "sylith", character: "trader" };
            const fields = { name: "Twin", password: "correct horse", ...who };
            return (await twin.post("/register", fields)).status;
        }),
    );
    assert.deepEqual(twins.sort(), [303, 422, 422, 422]);
});

test("a session protects pages, orders need the CSRF token, planets their owner", async () => {
    const stranger = new Commander(world.server, "Nobody");
    assert.match((await stranger.open("/p/1-1-8/overview")).text, /Sign in/);
    const bob = await Commander.register(world.server, "Bob");
    // Another's planet, or a lost one: the reports of the homeworld instead.
    const elsewhere = await bob.fetch("/p/1-1-8/buildings");
    assert.equal(elsewhere.status, 302);
    assert.equal(elsewhere.location, `/fn/game/game/p/${bob.planet}/reports`);
    assert.doesNotMatch((await bob.get("/p/1-1-8/buildings")).text, /Metal mine/);
    const theirs = await bob.order("build", { building: "metal_mine" }, "1-1-8");
    assert.equal(theirs.status, 404);
    bob.csrf = "forged";
    assert.equal((await bob.order("build", { building: "metal_mine" })).status, 403);
});

test("a building is finished by its workflow and shown at once", async () => {
    const cleo = await Commander.register(world.server, "Cleo");
    await cleo.listen();
    await cleo.mustOrder("build", { building: "metal_mine" });
    const { queue } = await planetOf(cleo);
    assert.equal(queue.length, 1);
    cleo.events.length = 0;
    const event = await until(() => cleo.heard("planet"), { what: "the planet event" });
    const late = event.at - queue[0].finishesAt;
    console.log(`building finished; the page heard of it ${late} ms after its time`);
    const planet = await planetOf(cleo);
    assert.equal(planet.buildings.metal_mine, 1);
    assert.deepEqual(planet.queue, []);
    assert.match(
        (await cleo.get(`/p/${cleo.planet}/parts/buildings`)).text,
        /Metal mine <small>level 1/,
    );
    cleo.close();
});

test("the queue builds in order; cancelling refunds; refusals change nothing", async () => {
    const dora = await rich("Dora");
    // Slow enough to be looked at.
    for (const building of ["research_lab", "metal_mine", "metal_mine", "crystal_mine"])
        await dora.mustOrder("build", { building });
    const { queue } = await planetOf(dora);
    assert.deepEqual(
        queue.map(({ building, level }) => [building, level]),
        [
            ["research_lab", 9],
            ["metal_mine", 11],
            ["metal_mine", 12],
            ["crystal_mine", 11],
        ],
    );
    // Without its first level the second leaves the queue too.
    await dora.mustOrder("cancel", { item: queue[1].id });
    const planet = await until(async () => {
        const now = await planetOf(dora);
        return now.queue.length === 0 && now;
    });
    assert.equal(planet.buildings.research_lab, 9);
    assert.equal(planet.buildings.metal_mine, 10);
    assert.equal(planet.buildings.crystal_mine, 11);

    const before = await planetOf(dora);
    for (const [path, fields, why] of [
        ["build", { building: "nano_factory" }, /not available/],
        ["build", { building: "constructor" }, /no such building/],
        ["yard", { unit: "light_fighter", count: 0 }, /at least one/],
        ["yard", { unit: "battle_ship", count: 1 }, /not available/],
        ["yard", { unit: "rocket_launcher", count: 9999999 }, /at most/],
        ["research", { tech: "toString" }, /no such research/],
        ["fleet", fleet("attack", "1-1-3", { light_fighter: 1 }), /not that many/],
    ]) {
        const refused = await dora.order(path, fields);
        assert.equal(refused.status, 422, path);
        assert.match(dora.error(refused), why);
    }
    assert.deepEqual(await planetOf(dora), before);
    dora.close();
});

test("the fuel estimate fills its own place, not the page", async () => {
    const fay = await rich("Fay", { small_cargo: 3 });
    const { text } = await fay.open(`/p/${fay.planet}/fleet`);
    // htmx elements inherit the target of the form around them.
    assert.match(text, /id="estimate"[^>]* hx-target="this"/);
    const fields = fleet("transport", "1-1-15", { small_cargo: 1 });
    assert.match((await fay.order("estimate", fields)).text, /Flight .* fuel/s);
    fay.close();
});

test("research and shipyard", async () => {
    const eve = await rich("Eve");
    await eve.mustOrder("research", { tech: "energy_technology" });
    await until(async () => (await playerOf(eve)).research.energy_technology === 1);
    assert.equal((await playerOf(eve)).researching ?? null, null);
    await until(() => eve.heard("toast", "Energy technology level 1 is researched"));
    await eve.mustOrder("yard", { unit: "rocket_launcher", count: 4, page: "defense" });
    const planet = await until(async () => {
        const now = await planetOf(eve);
        return now.yard.length === 0 && now;
    });
    assert.deepEqual(planet.units, { rocket_launcher: 4 });
    eve.close();
});

test("nothing failed on the way", async () => {
    assert.deepEqual(await failures(), []);
});
