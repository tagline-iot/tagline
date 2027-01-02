// Conquest: loyalty worn down wave by wave, and all that a planet takes with
// it when it changes hands.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { levelForMore } from "../src/rules/galaxy.js";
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

const research = { computer_technology: 9, astrophysics: 3 };

/** A second planet for a commander, beside the first, made by hand. */
async function settle(commander, position, change) {
    const [galaxy, system] = commander.planet.split("-").map(Number);
    const id = `${galaxy}-${system}-${position}`;
    const home = await planetOf(commander);
    await world.server.admin("PUT", `/api/data/game/game_planets/${id}`, {
        ...home,
        position,
        name: "Outpost",
        home: false,
        units: {},
        updatedAt: Date.now(),
        ...change,
    });
    await world.server.patch("game_players", commander.id, { planets: [commander.planet, id] });
    return id;
}

test("waves with governors conquer a colony; its owner's fleets go home", async () => {
    const ada = await rich("Ada", { cruiser: 80, governor_ship: 8 });
    const bo = await rich("Bob", { small_cargo: 5 });
    await world.server.patch("game_players", "ada", { research });
    const outpost = await settle(bo, 14, { units: { small_cargo: 3, rocket_launcher: 2 } });

    await world.server.patch("game_planets", outpost, { buildings: { star_gate: 4 } });

    const refusal = async (...order) => ada.error(await ada.order("fleet", fleet(...order)));
    assert.match(await refusal("conquer", bo.planet, { governor_ship: 1 }), /homeworld/);
    assert.match(await refusal("conquer", outpost, { cruiser: 1 }), /Send a governor/);
    assert.match(
        (
            await ada.get(
                `/p/${ada.planet}/galaxy?system=${outpost.split("-")[1]}&galaxy=1&view=table`,
            )
        ).text,
        /type=conquer/,
    );

    // Bo's cargo ships are away, on a slow flight, when the planet falls.
    await bo.mustOrder(
        "fleet",
        { ...fleet("transport", bo.planet, { small_cargo: 3 }), percent: 10 },
        outpost,
    );
    // An order still in the shipyard is lost with it.
    await bo.mustOrder("yard", { unit: "rocket_launcher", count: 1000 }, outpost);
    for (let wave = 0; wave < 8; wave += 1)
        await ada.mustOrder("fleet", fleet("conquer", outpost, { cruiser: 10, governor_ship: 1 }));
    await until(() => bo.heard("toast", "Attack!"), { seconds: 3 });

    const taken = await until(
        async () => {
            const planet = await world.server.document("game_planets", outpost);
            return planet.ownerId === "ada" && planet;
        },
        { seconds: 60, what: "the outpost to fall" },
    );
    assert.equal(taken.loyalty.value, 50);
    assert.deepEqual([taken.queue, taken.yard, taken.battle], [[], [], null]);
    assert.ok(taken.units.cruiser > 0, "the last wave stays");
    assert.deepEqual((await playerOf(ada)).planets, [ada.planet, outpost]);
    assert.deepEqual((await playerOf(bo)).planets, [bo.planet]);

    const map = await world.server.document("game_map", `${outpost[0]}-0`);
    assert.equal(map.planets[outpost].ownerId, "ada");

    const { gates } = await world.server.document("game_rounds", "current");
    assert.deepEqual(gates[outpost], { level: 4, ownerId: "ada", ownerName: "Ada" });

    // At least four battles, each starting from where the last one ended.
    const battles = (await world.server.all("game_battles"))
        .map(({ data }) => data)
        .filter(({ planetId, result }) => planetId === outpost && result?.loyalty)
        .sort((a, b) => a.endedAt - b.endedAt);
    assert.ok(battles.length >= 4, `${battles.length} battles`);
    for (const { result } of battles) {
        const { from, to } = result.loyalty;
        assert.ok(to === 0 || (from - to >= 20 && from - to <= 30), `${from} to ${to}`);
    }
    assert.deepEqual(
        battles.map(({ result }) => result.loyalty.conquered),
        battles.map((_, index) => index === battles.length - 1),
    );

    await until(async () => (await missionsOf(ada, bo)).length === 0, {
        seconds: 60,
        what: "every fleet to land",
    });
    // The governor who took it is its government; nobody attacked it afterwards.
    const [home, colony] = [
        await planetOf(ada),
        await world.server.document("game_planets", outpost),
    ];
    assert.equal((home.units.governor_ship ?? 0) + (colony.units.governor_ship ?? 0), 7);
    assert.equal(home.units.cruiser + colony.units.cruiser, 80);
    assert.equal((await playerOf(ada)).fleets, 0);
    assert.equal((await playerOf(bo)).fleets, 0);
    assert.equal((await planetOf(bo)).units.small_cargo, 8, "Bo's ships landed at home");

    // Bo is told, and pages of the lost planet lead to the report.
    const lost = await until(async () =>
        (await reportsOf(bo)).find(({ data }) => /^Ada conquered Outpost/.test(data.title)),
    );
    assert.match((await bo.get(`/p/${bo.planet}/reports/${lost.id}`)).text, /new commander/);
    const page = await bo.fetch(`/p/${outpost}/overview`);
    assert.equal(page.location, `/fn/game/game/p/${bo.planet}/reports`);
    assert.match((await ada.get(`/p/${outpost}/overview`)).text, /\d+ of 100/);
    ada.close();
    bo.close();
});

test("how loyal a planet is stands in the galaxy, the form and the report", async () => {
    const eve = await rich("Eve", { cruiser: 20, governor_ship: 1 });
    const fay = await rich("Fay");
    await world.server.patch("game_players", "eve", { research });
    const outpost = await settle(fay, 12, {});
    const [galaxy, system] = outpost.split("-");
    const table = async () =>
        (await eve.get(`/p/${eve.planet}/galaxy?view=table&galaxy=${galaxy}&system=${system}`)).text;
    assert.doesNotMatch(await table(), /data-loyalty/);
    const order = fleet("conquer", outpost, { cruiser: 20, governor_ship: 1 });
    assert.match((await eve.order("estimate", order)).text, /at least 4 more\s+wins/);

    await eve.mustOrder("fleet", order);
    const shaken = await until(async () =>
        (await reportsOf(eve)).find(({ data }) => data.kind === "battle"),
    );
    const { to } = shaken.data.details.loyalty;
    assert.match(shaken.data.title, new RegExp(`its loyalty fell from 100 to ${to}$`));
    assert.match(await table(), new RegExp(`data-loyalty="${to}"`));
    const place = (await eve.get(`/p/${eve.planet}/parts/place?at=${outpost}`)).text;
    assert.match(place, new RegExp(`data-loyalty="${to}"`));
    const page = (await eve.get(`/p/${eve.planet}/reports/${shaken.id}`)).text;
    assert.match(page, /at least 3 more\s+wins[^]*type=conquer[^]*Send the next fleet/);

    // The next fleet is filled in like the last one, as far as there are ships.
    await until(async () => (await missionsOf(eve)).length === 0, { seconds: 40 });
    const [, link] = /href="[^"]*(\/p\/[^"]*type=conquer[^"]*)"[^>]*>\s*Send the next/.exec(page);
    await world.server.patch("game_planets", eve.planet, { units: { cruiser: 15 } });
    const form = (await eve.get(link.replaceAll("&amp;", "&"))).text;
    assert.match(form, /name="ship.cruiser"\s+value="15"/);
    assert.match(form, /name="ship.governor_ship"\s+value="1"/);

    // An attack leaves the loyalty alone, and says so before and after.
    const attack = fleet("attack", outpost, { cruiser: 15 });
    assert.match((await eve.order("estimate", attack)).text, /an attack does not lower/);
    await eve.mustOrder("fleet", attack);
    const plain = await until(async () =>
        (await reportsOf(eve)).find(({ data }) => /^Attack on Outpost/.test(data.title)),
    );
    const told = (await eve.get(`/p/${eve.planet}/reports/${plain.id}`)).text;
    assert.match(told, /an attack does not lower[^]*type=conquer[^]*Conquer it/);
    eve.close();
    fay.close();
});

test("a planet stays with its owner when the winner may hold no more", async () => {
    const cy = await rich("Cyd", { cruiser: 20, governor_ship: 1, espionage_probe: 9 });
    const di = await rich("Dia");
    await world.server.patch("game_players", "cyd", { research });
    const outpost = await settle(di, 13, { loyalty: { value: 0, at: Date.now() + 60_000 } });
    await cy.mustOrder("fleet", fleet("spy", outpost, { espionage_probe: 9 }));
    await cy.mustOrder("fleet", fleet("conquer", outpost, { cruiser: 20, governor_ship: 1 }));
    // Its last free place is gone before the fleet arrives.
    await world.server.patch("game_players", "cyd", { planets: [cy.planet, "3-1-1", "3-1-2"] });
    await until(async () => (await missionsOf(cy)).length === 0, { seconds: 40 });
    const reports = await until(async () => {
        const found = (await reportsOf(cy)).map(({ data }) => data);
        return found.some(({ kind }) => kind === "battle") && found;
    });
    const { details } = reports.find(({ kind }) => kind === "battle");
    assert.deepEqual(details.loyalty, { from: 0, to: 0, conquered: false, full: true });
    assert.equal(reports.find(({ kind }) => kind === "spy").details.loyalty, 0);
    assert.equal((await world.server.document("game_planets", outpost)).ownerId, "dia");

    // It says so before a fleet is sent, and what is missing.
    const next = `astrophysics ${levelForMore(research)}`;
    for (const view of ["table", "map"])
        assert.match(
            (await cy.get(`/p/${cy.planet}/galaxy?view=${view}`)).text,
            new RegExp(`You hold 3 of 3 planets[^]*${next}`),
        );
    const form = fleet("conquer", outpost, {});
    assert.match((await cy.order("estimate", form)).text, new RegExp(next));
    assert.doesNotMatch((await cy.order("estimate", { ...form, type: "attack" })).text, /astro/);
    await world.server.patch("game_planets", cy.planet, { units: { governor_ship: 1 } });
    const refused = await cy.order("fleet", fleet("conquer", outpost, { governor_ship: 1 }));
    assert.match(cy.error(refused), new RegExp(next));
    cy.close();
    di.close();
});

test("nothing failed on the way", async () => {
    assert.deepEqual(await failures(), []);
});
