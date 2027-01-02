// Computer players among people: they come and go, build, talk and raid, all
// through their schedule. They think faster than usual here.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { Commander } from "./commander.js";
import { until } from "./server.js";
import { failures, fleet, keepOnline, rich, useServer, world } from "./support.js";

useServer({ deploy: ["--bots", "2"] });

const document = (...at) => world.server.document(...at);

test("they come online, are marked, and build by themselves", async () => {
    await world.server.patch("game_settings", "universe", { botPace: 0.01, botSleepHours: 0 });
    for (const id of ["oldboris", "lunatide"])
        await world.server.patch("game_bots", id, { nextAt: 0 });
    const ann = await Commander.register(world.server, "Ann");
    await until(async () => (await document("game_bots", "all")).online.length > 0, {
        what: "a bot to come online",
    });
    const { home } = await document("game_players", "oldboris");
    await until(
        async () => {
            const { buildings, queue } = await document("game_planets", home);
            return Object.keys(buildings).length + queue.length > 0;
        },
        { seconds: 40, what: "a building" },
    );
    const [galaxy, system] = home.split("-");
    const table = `/p/${ann.planet}/galaxy?view=table&galaxy=${galaxy}&system=${system}`;
    assert.match((await ann.get(table)).text, /OldBoris<\/a>|CPU/);
    assert.match((await ann.get(table)).text, /class="cpu"/);
});

test("one from before there were races gets its own", async () => {
    const { race, character } = await document("game_players", "oldboris");
    await world.server.patch("game_players", "oldboris", { race: null, character: null });
    await until(async () => (await document("game_players", "oldboris")).race === race, {
        seconds: 30,
        what: "a race",
    });
    assert.equal((await document("game_players", "oldboris")).character, character);
});

test("nobody can sign in or sign up as one", async () => {
    const thief = new Commander(world.server, "LunaTide");
    await thief.open("/register");
    const fields = { name: "LunaTide", password: "correct horse" };
    const taken = await thief.post("/register", fields);
    assert.equal(taken.status, 422);
    assert.match(thief.error(taken), /taken/);
    assert.equal((await thief.post("/login", fields)).status, 422);
});

test("one answers a message, and says what it is", async () => {
    const bea = await Commander.register(world.server, "Bea");
    await bea.listen();
    const ask = await bea.order("say?with=oldboris", { text: "Hi! Are you a bot?" });
    assert.equal(ask.status, 200);
    await until(() => bea.heard("toast", "OldBoris"), { seconds: 60, what: "an answer" });
    assert.match(bea.heard("toast", "OldBoris").data, /computer player|CPU player/);
    bea.close();
});

test("a raider scouts before it attacks, and spares a beginner", async () => {
    const cat = await rich("Cat");
    await keepOnline("lunatide");
    const { home } = await document("game_players", "lunatide");
    await world.server.patch("game_players", "lunatide", {
        research: { computer_technology: 4, espionage_technology: 8, weapon_technology: 5 },
    });
    await world.server.patch("game_planets", home, {
        units: { cruiser: 60, small_cargo: 40, espionage_probe: 20 },
        resources: { metal: 9000, crystal: 9000, deuterium: 900000 },
    });
    const battle = await until(
        async () =>
            (await world.server.all("game_battles")).find(
                ({ data }) => data.attackerId === "lunatide",
            )?.data,
        { seconds: 90, what: "a raid" },
    );
    // Pirates and the other bot are in reach, and Cat, who has no points yet.
    assert.ok(["pirates", "oldboris"].includes(battle.defenderId), battle.defenderId);
    const spied = (await world.server.all("game_reports")).filter(
        ({ data }) => data.playerId === "lunatide" && data.kind === "spy",
    );
    assert.ok(spied.some(({ data }) => data.details.target === battle.planetId));
    cat.close();
});

test("one who notices an attack saves its fleet and builds defenses", async () => {
    await world.server.patch("game_settings", "universe", { fleetSpeed: 500 });
    await keepOnline("oldboris");
    await world.server.patch("game_bots", "oldboris", { skill: 1, judgedAt: Date.now() });
    const { home } = await document("game_players", "oldboris");
    await world.server.patch("game_planets", home, {
        units: { large_cargo: 20 },
        buildings: { shipyard: 2 },
        resources: { metal: 50000, crystal: 50000, deuterium: 50000 },
    });
    const dan = await rich("Dan", { cruiser: 200 });
    // The ranking is all it has to judge the danger by. Its job runs every minute.
    const row = { id: "dan", name: "Dan", total: 6000, military: 5800 };
    await world.server.admin("PUT", "/api/data/game/game_rankings/current", {
        at: Date.now(),
        count: 1,
        players: [row],
    });
    const of = async (type) =>
        (await world.server.all("game_missions")).find(
            ({ data }) => data.ownerId === "oldboris" && data.type === type,
        )?.data;
    await dan.mustOrder("fleet", fleet("attack", home, { cruiser: 200 }, { percent: 40 }));
    const fled = await until(() => of("transport"), { seconds: 60, what: "its escape" });
    assert.ok(fled.units.large_cargo > 0, JSON.stringify(fled.units));
    const battle = await until(
        async () =>
            (await world.server.all("game_battles")).find(
                ({ data }) => data.attackerId === "dan" && data.result,
            )?.data,
        { seconds: 90, what: "the battle" },
    );
    assert.equal(battle.start.defender.large_cargo ?? 0, 0);
    assert.ok(battle.start.defender.rocket_launcher > 0 || battle.start.defender.light_laser > 0);
    dan.close();
});

test("a careful one hides its fleet before it leaves", async () => {
    const { home } = await document("game_players", "lunatide");
    await world.server.patch("game_planets", home, {
        units: { cruiser: 30, rocket_launcher: 3 },
        resources: { metal: 0, crystal: 0, deuterium: 90000 },
    });
    await world.server.patch("game_bots", "lunatide", { skill: 0.9, online: true, until: 0 });
    const hidden = await until(
        async () =>
            (await world.server.all("game_missions")).find(
                ({ data }) => data.ownerId === "lunatide" && data.type === "transport",
            )?.data,
        { seconds: 40, what: "the fleet to leave" },
    );
    assert.ok(hidden.units.cruiser > 0);
    assert.deepEqual(hidden.cargo, { metal: 0, crystal: 0, deuterium: 0 });
});

test("they can be sent home, and their planets stay", async () => {
    await world.server.admin("POST", "/fn/game/game-seed", { systems: 8, bots: 0 });
    assert.deepEqual((await document("game_bots", "all")).online, []);
    const { turns } = await document("game_bots", "oldboris");
    await Bun.sleep(6000);
    assert.equal((await document("game_bots", "oldboris")).turns, turns);
    assert.ok(await document("game_planets", (await document("game_players", "oldboris")).home));
});

test("nothing failed on the way", async () => {
    assert.deepEqual(await failures(), []);
    const { invocations } = await world.server.admin(
        "GET",
        "/api/invocations/game?function=game-bots&limit=100",
    );
    assert.ok(invocations.length > 0);
    assert.doesNotMatch(world.server.log(), /turn of \w+ failed/);
});
