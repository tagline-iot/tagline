// Workflows and pages over a power cut: the server is killed without
// warning while a building is under construction, a fleet flies and a battle
// is fought, and started again on the same directory.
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

useServer({ speed: 2000 });

test("orders survive a server that is killed", async () => {
    const ann = await rich("Ann", { cruiser: 30, small_cargo: 5 });
    const ben = await rich("Ben", { light_fighter: 200, rocket_launcher: 40 });
    await world.server.patch("game_players", "ann", { research: { computer_technology: 3 } });
    await ann.mustOrder("build", { building: "metal_mine" });
    await ann.mustOrder("build", { building: "crystal_mine" });
    await ann.mustOrder("research", { tech: "energy_technology" });
    await ann.mustOrder("fleet", fleet("attack", ben.planet, { cruiser: 30 }));
    await ann.mustOrder(
        "fleet",
        fleet("transport", ben.planet, { small_cargo: 5 }, { "cargo.metal": 700 }),
    );

    // In the middle of the battle, and twice more at moments nobody chose.
    await until(() => ann.heard("toast", "round 1"), { seconds: 30, what: "the first round" });
    const started = [];
    for (const pause of [0, 700, 150]) {
        await Bun.sleep(pause);
        await world.server.kill();
        const at = Date.now();
        await world.server.boot();
        started.push(Date.now() - at);
    }
    console.log(`the server was up again after ${started.join(", ")} ms`);
    const back = Date.now();

    await until(async () => (await missionsOf(ann)).length === 0, {
        seconds: 40,
        what: "both fleets to come home",
    });
    console.log(`every fleet was home ${Date.now() - back} ms after the last start`);
    const planet = await until(async () => {
        const now = await planetOf(ann);
        return now.queue.length === 0 && now;
    });
    assert.equal(planet.buildings.metal_mine, 11);
    assert.equal(planet.buildings.crystal_mine, 11);
    await until(async () => (await playerOf(ann)).research.energy_technology === 1);
    assert.equal((await playerOf(ann)).fleets, 0);

    // Every step may have run twice; nothing happened twice.
    const [battle, ...more] = (await world.server.all("game_battles")).map(({ data }) => data);
    assert.equal(more.length, 0);
    assert.deepEqual(
        battle.rounds.map(({ round }) => round),
        battle.rounds.map((_, index) => index + 1),
    );
    assert.equal(planet.units.cruiser ?? 0, 30 - (battle.result.lost.attacker.cruiser ?? 0));
    assert.equal(planet.units.small_cargo, 5);
    const kinds = (await reportsOf(ann))
        .map(({ data }) => data.kind)
        // How many levels the battle brings is up to its dice.
        .filter((kind) => kind !== "level")
        .sort();
    assert.deepEqual(kinds, ["battle", "landed", "landed", "research", "transport", "welcome"]);

    // The pages that were open are connected again and hear what comes next.
    await until(() => ann.heard("_gap") || ann.heard("toast", "back at"), { what: "news" });
    ann.events.length = 0;
    await ann.mustOrder("build", { building: "metal_mine" });
    await until(() => ann.heard("planet"));
    ann.close();
    ben.close();
});

test("nothing failed on the way", async () => {
    assert.deepEqual(await failures(), []);
});
