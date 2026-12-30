// The other missions, and the ranking the cron job makes.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { Commander } from "./commander.js";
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

test("transport, spying, recycling, colonies and recall", async () => {
    const kit = await rich("Kit", {
        small_cargo: 10,
        espionage_probe: 9,
        recycler: 2,
        colony_ship: 1,
    });
    await world.server.patch("game_players", "kit", {
        research: { computer_technology: 8, astrophysics: 1 },
    });
    await world.server.patch("game_planets", kit.planet, {
        units: { small_cargo: 10, espionage_probe: 9, recycler: 2, colony_ship: 1 },
    });
    const lea = await rich("Lea", { rocket_launcher: 7 });
    const [galaxy, system] = kit.planet.split("-");
    const empty = `${galaxy}-${system}-15`;
    await world.server.admin("PUT", `/api/data/game/game_debris/${lea.planet}`, {
        metal: 5000,
        crystal: 7,
        deuterium: 0,
        updatedAt: Date.now(),
    });

    await kit.mustOrder(
        "fleet",
        fleet("transport", lea.planet, { small_cargo: 2 }, { "cargo.metal": 9000 }),
    );
    await kit.mustOrder("fleet", fleet("spy", lea.planet, { espionage_probe: 9 }));
    await kit.mustOrder("fleet", fleet("recycle", lea.planet, { recycler: 2 }));
    await kit.mustOrder("fleet", fleet("colonize", empty, { colony_ship: 1 }));
    const refused = await kit.order(
        "fleet",
        fleet("transport", lea.planet, { small_cargo: 1 }, { "cargo.metal": 99000 }),
    );
    assert.match(kit.error(refused), /does not fit/);

    await until(async () => (await playerOf(kit)).fleets === 0, {
        seconds: 40,
        what: "every fleet to land",
    });
    const kinds = (await reportsOf(kit)).map(({ data }) => data.kind).sort();
    assert.deepEqual(kinds, [
        "colonize",
        "landed",
        "landed",
        "landed",
        "recycle",
        "spy",
        "transport",
        "welcome",
    ]);
    const spied = (await reportsOf(kit)).find(({ data }) => data.kind === "spy").data;
    assert.deepEqual(spied.details.units, { rocket_launcher: 7 });
    assert.equal(await world.server.document("game_debris", lea.planet), null);
    assert.deepEqual((await playerOf(kit)).planets, [kit.planet, empty]);
    assert.equal((await world.server.document("game_planets", empty)).ownerId, "kit");
    const map = await world.server.document("game_map", `${galaxy}-0`);
    assert.deepEqual([map.planets[empty].name, map.planets[empty].ownerId], ["Colony", "kit"]);
    assert.deepEqual((await planetOf(kit)).units, {
        small_cargo: 10,
        espionage_probe: 9,
        recycler: 2,
    });

    // A slow fleet, called back at once.
    await kit.mustOrder("fleet", {
        ...fleet("transport", lea.planet, { small_cargo: 1 }),
        percent: 10,
    });
    const [{ id, data }] = await missionsOf(kit);
    assert.ok(data.flightMs > 5000);
    await kit.mustOrder("recall", { mission: id });
    await until(async () => (await planetOf(kit)).units.small_cargo === 10, { seconds: 10 });
    // The run that waits for the arrival must not fly the fleet again.
    assert.equal(await world.server.document("game_missions", id), null);
    kit.close();
    lea.close();
});

test("the ranking is made by the cron job and pushed to the page", async () => {
    const max = await Commander.register(world.server, "Max");
    const page = await max.open(`/p/${max.planet}/ranking`);
    const streams = [...page.text.matchAll(/sse-connect="([^"]+)"/g)].map(([, url]) => url);
    assert.equal(streams.length, 2);
    max.stream = streams[1].replaceAll("&amp;", "&");
    await max.listen();
    await until(() => max.heard("ranking"), { seconds: 70, what: "the ranking event" });
    const ranking = await world.server.document("game_rankings", "current");
    assert.ok(ranking.players.some(({ id }) => id === "max"));
    assert.ok(!ranking.players.some(({ id }) => id === "pirates"));
    assert.match((await max.get(`/p/${max.planet}/parts/ranking`)).text, /commanders/);
    max.close();
});

test("nothing failed on the way", async () => {
    assert.deepEqual(await failures(), []);
});
