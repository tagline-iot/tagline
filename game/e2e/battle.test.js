// Attacks: the mission workflow, rounds pushed live, and one battle at a time.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { spentOnUnits } from "../src/rules/score.js";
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

test("an attack: alarm, rounds pushed live, loot, debris, reports, and the way home", async () => {
    const finn = await rich("Finn", { cruiser: 60, large_cargo: 20 });
    const gus = await rich("Gus", { light_fighter: 200, rocket_launcher: 50 });
    await finn.mustOrder("fleet", fleet("attack", gus.planet, { cruiser: 60, large_cargo: 20 }));
    await until(() => gus.heard("toast", "Attack!"), { seconds: 3 });
    assert.match(
        (await gus.get(`/p/${gus.planet}/parts/fleets`)).text,
        /class="alarm">\s*<b>Attack/,
    );
    const [{ id }] = await missionsOf(finn);

    await until(async () => (await world.server.document("game_battles", id))?.result, {
        seconds: 30,
    });
    const battle = await world.server.document("game_battles", id);
    assert.equal(battle.result.winner, "attacker");
    for (const { round } of battle.rounds)
        for (const side of [finn, gus]) await until(() => side.heard("toast", `round ${round}`));
    await until(async () => !(await world.server.document("game_missions", id)), { seconds: 30 });

    // Every ship and unit is accounted for.
    const home = await planetOf(finn);
    assert.equal(home.units.cruiser, 60 - (battle.result.lost.attacker.cruiser ?? 0));
    const target = await planetOf(gus);
    assert.equal(target.battle ?? null, null);
    assert.equal(
        target.units.rocket_launcher ?? 0,
        50 -
            (battle.result.lost.defender.rocket_launcher ?? 0) +
            (battle.result.repaired.rocket_launcher ?? 0),
    );
    assert.ok(battle.result.loot.metal > 0);
    assert.ok((await world.server.document("game_debris", gus.planet)).metal > 0);
    assert.equal((await playerOf(finn)).fleets, 0);

    const kinds = await until(async () => {
        const found = (await reportsOf(finn)).map(({ data }) => data.kind).sort();
        return found.includes("landed") && found;
    });
    // Both sides have learnt from it.
    assert.deepEqual(kinds, ["battle", "landed", "level", "welcome"]);
    const { lost, repaired } = battle.result;
    assert.equal(
        (await playerOf(finn)).experience,
        spentOnUnits(lost.defender) - spentOnUnits(repaired),
    );
    assert.equal((await playerOf(gus)).experience, spentOnUnits(lost.attacker));
    const [report] = (await reportsOf(gus)).filter(({ data }) => data.kind === "battle");
    const shown = (await gus.get(`/p/${gus.planet}/reports/${report.id}`)).text;
    assert.match(shown, /Attacker sent[^]*20 Large cargo[^]*60 Cruiser[^]*Attacker lost/);
    assert.match(shown, /Defender had[^]*200 Light fighter[^]*50 Rocket launcher[^]*Defender lost/);
    assert.equal((await finn.get(`/p/${finn.planet}/reports/${report.id}`)).status, 404);
    finn.close();
    gus.close();
});

test("two attacks on one planet at once: the second waits for its turn", async () => {
    const hal = await rich("Hal", { cruiser: 40 });
    const ivy = await rich("Ivy", { cruiser: 40 });
    const jon = await rich("Jon", { small_shield_dome: 1, rocket_launcher: 30 });
    await Promise.all(
        [hal, ivy].map((one) =>
            one.mustOrder("fleet", fleet("attack", jon.planet, { cruiser: 40 })),
        ),
    );
    await until(
        async () => {
            return (await missionsOf(hal, ivy)).length === 0;
        },
        { seconds: 50, what: "both fleets to come home" },
    );
    const fought = (await world.server.all("game_battles")).filter(
        ({ data }) => data.defenderId === "jon",
    );
    assert.equal(fought.length, 2);
    const [first, second] = fought.map(({ data }) => data).sort((a, b) => a.endedAt - b.endedAt);
    assert.ok(second.rounds.length === 0 || second.endedAt > first.endedAt);
    assert.equal((await planetOf(jon)).battle ?? null, null);
    for (const one of [hal, ivy, jon]) one.close();
});

test("nothing failed on the way", async () => {
    assert.deepEqual(await failures(), []);
});
