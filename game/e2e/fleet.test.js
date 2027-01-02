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

test("ships move to a colony, defend it, and are its to send", async () => {
    const max = await rich("Mover", { battle_ship: 5, small_cargo: 2 });
    const colony = (await rich("Settled")).planet;
    // That planet becomes a colony of Mover.
    await world.server.patch("game_planets", colony, { ownerId: "mover", home: false });
    await world.server.patch("game_players", "mover", { planets: [max.planet, colony] });

    const card = await max.get(`/p/${max.planet}/parts/place?at=${colony}`);
    assert.match(card.text, /type=deploy[^>]*>\s*move ships here/);
    const own = await max.get(`/p/${max.planet}/parts/place?at=${max.planet}`);
    assert.doesNotMatch(own.text, /type=(deploy|transport)/);

    const ships = { battle_ship: 3, small_cargo: 1 };
    await max.mustOrder("fleet", fleet("deploy", colony, ships, { "cargo.metal": 700 }));
    const at = async (id) => (await world.server.document("game_planets", id)).units;
    await until(async () => (await at(colony)).battle_ship === 3, { what: "the ships to arrive" });
    assert.deepEqual(await at(colony), ships);
    assert.deepEqual(await at(max.planet), { battle_ship: 2, small_cargo: 1 });
    assert.equal((await playerOf(max)).fleets, 0, "the slot is free again");

    // They are the colony's now: it fights with them, and sends them.
    const attacker = await rich("Raider", { light_fighter: 5 });
    await attacker.mustOrder("fleet", fleet("attack", colony, { light_fighter: 5 }));
    const battle = await until(
        async () =>
            (await world.server.all("game_battles")).find(
                ({ data }) => data.planetId === colony && data.result,
            )?.data,
        { seconds: 40, what: "the battle" },
    );
    assert.equal(battle.start.defender.battle_ship, 3);
    assert.equal(battle.result.winner, "defender");
    await max.mustOrder("fleet", fleet("deploy", max.planet, { battle_ship: 1 }), colony);
    await until(async () => (await at(max.planet)).battle_ship === 3, { what: "one to return" });
    for (const one of [max, attacker]) one.close();
});

test("transport, spying, recycling, colonies and recall", async () => {
    const kit = await rich("Kit", {
        small_cargo: 10,
        espionage_probe: 9,
        recycler: 2,
        colony_ship: 1,
    });
    await world.server.patch("game_players", "kit", {
        // Too good a spy for seven rocket launchers.
        research: { computer_technology: 8, astrophysics: 1, espionage_technology: 12 },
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
    const card = () => kit.get(`/p/${kit.planet}/parts/place?at=${empty}`);
    const landOf = ({ text }) => text.match(/\d+(?= fields)|\d+(?=%)/g);
    const promised = landOf(await card());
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
    assert.equal(promised.length, 4);
    assert.deepEqual(landOf(await card()), promised, "the colony is what the card promised");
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

test("armed planets shoot down probes, and a lost swarm tells nothing", async () => {
    const ida = await rich("Ida", { espionage_probe: 14 });
    await world.server.patch("game_players", "ida", { research: { computer_technology: 8 } });
    const jon = await rich("Jon", { rocket_launcher: 1000 });
    const spyReports = async (who, kind) =>
        (await reportsOf(who)).map(({ data }) => data).filter((data) => data.kind === kind);
    const landed = () =>
        until(async () => (await playerOf(ida)).fleets === 0, { seconds: 40, what: "no fleet" });

    // 90% at most: of ten, always nine.
    await ida.mustOrder("fleet", fleet("spy", jon.planet, { espionage_probe: 10 }));
    await landed();
    const [first] = await spyReports(ida, "spy");
    assert.deepEqual([first.details.probes, first.details.lost], [10, 9]);
    assert.ok(first.details.resources);
    assert.equal(first.details.units, null);
    assert.equal((await planetOf(ida)).units.espionage_probe, 5);

    // Single ones: each has one chance in ten, so at least one is lost.
    for (let n = 0; n < 5; n += 1)
        await ida.mustOrder("fleet", fleet("spy", jon.planet, { espionage_probe: 1 }));
    await landed();
    const single = (await spyReports(ida, "spy")).filter(({ details }) => details.probes === 1);
    assert.equal(single.length, 5);
    const lost = single.filter(({ details }) => details.lost === 1);
    assert.ok(lost.length > 0);
    for (const { title, details } of lost) {
        assert.match(title, /were shot down/);
        assert.ok(!("resources" in details) && !("units" in details));
    }
    assert.equal((await planetOf(ida)).units.espionage_probe ?? 0, 5 - lost.length);
    assert.equal((await missionsOf(ida)).length, 0);
    const noticed = await spyReports(jon, "spied");
    assert.equal(noticed.filter(({ title }) => /shot down/.test(title)).length, lost.length);

    const [{ id }] = (await reportsOf(ida)).filter(({ data }) => data.details.lost === 9);
    const page = (await ida.get(`/p/${ida.planet}/reports/${id}`)).text;
    assert.match(page, /Probes shot down[^]*9 of 10/);
    assert.match((await jon.get(`/p/${jon.planet}/overview`)).text, /shoots down 90% of probes/);
    ida.close();
    jon.close();
});

test("the ranking is made by the cron job and pushed to the page", async () => {
    const max = await Commander.register(world.server, "Max");
    const page = await max.open(`/p/${max.planet}/ranking`);
    const streams = [...page.text.matchAll(/sse-connect="([^"]+)"/g)].map(([, url]) => url);
    assert.equal(streams.length, 2);
    max.stream = streams[1].replaceAll("&amp;", "&");
    await max.listen();
    await until(() => max.heard("ranking"), { seconds: 70, what: "the ranking event" });
    // The stream sends the latest events again: that one may be older than Max.
    const ranking = await until(
        async () => {
            const current = await world.server.document("game_rankings", "current");
            return current.players.some(({ id }) => id === "max") && current;
        },
        { seconds: 70, what: "Max in the ranking" },
    );
    assert.ok(!ranking.players.some(({ id }) => id === "pirates"));
    assert.match((await max.get(`/p/${max.planet}/parts/ranking`)).text, /commanders/);
    max.close();
});

test("nothing failed on the way", async () => {
    assert.deepEqual(await failures(), []);
});
