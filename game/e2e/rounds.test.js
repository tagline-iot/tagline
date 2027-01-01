// A round from its opening to the next one: signing up early, the star gate,
// the hall of fame, and a new world with the old accounts.
import assert from "node:assert/strict";
import { join } from "node:path";
import { test } from "bun:test";
import { Commander } from "./commander.js";
import { until } from "./server.js";
import { failures, fleet, planetOf, playerOf, rich, useServer, world } from "./support.js";

useServer({ deploy: ["--opens", "+1 hour"] });

const DEPLOY = join(import.meta.dir, "../deploy.sh");
const roundNow = () => world.server.document("game_rounds", "current");
const refused = async (commander, path, fields, why) => {
    const no = await commander.order(path, fields);
    assert.equal(no.status, 422);
    assert.match(commander.error(no), why);
};

let ann;

test("before the opening people sign up and talk, and nothing is ordered or produced", async () => {
    const { number, opensAt } = await roundNow();
    assert.equal(number, 1);
    assert.ok(opensAt > Date.now() + 50 * 60_000);
    const visitor = new Commander(world.server, "Visitor");
    assert.match((await visitor.open("/register")).text, /Round 1 opens in/);

    ann = await Commander.register(world.server, "Ann");
    const page = (await ann.get(`/p/${ann.planet}/overview`)).text;
    assert.match(page, /Round 1 opens in/);
    assert.match(page, /data-rate="0"/);
    assert.doesNotMatch(page, /data-rate="[1-9]/);
    const planet = await planetOf(ann);
    assert.equal(planet.updatedAt, opensAt);
    assert.ok((await playerOf(ann)).protectedUntil > opensAt);
    await refused(ann, "build", { building: "metal_mine" }, /not opened yet/);
    await refused(ann, "fleet", fleet("attack", "1-1-1", { cruiser: 1 }), /not opened yet/);
    await ann.mustOrder("rename", { name: "Early bird" });
    await ann.mustOrder("diplomacy", { what: "found", tag: "ORB", name: "Orbital League" });
    assert.deepEqual((await planetOf(ann)).resources, planet.resources);

    // The time comes.
    const now = Date.now();
    await world.server.patch("game_rounds", "current", { opensAt: now });
    await world.server.patch("game_planets", ann.planet, { updatedAt: now });
    await ann.mustOrder("build", { building: "metal_mine" });
    assert.doesNotMatch((await ann.get(`/p/${ann.planet}/overview`)).text, /opens in/);
});

test("a star gate stands on colonies only, and the last level wins", async () => {
    const ben = await rich("Ben");
    await world.server.patch("game_settings", "universe", { gateLevels: 2 });
    const research = { energy_technology: 5, astrophysics: 3 };
    await world.server.patch("game_players", ann.id, { research, protectedUntil: 0 });
    const riches = { metal: 900000, crystal: 900000, deuterium: 900000 };
    const buildings = { robot_factory: 5, metal_mine: 1 };
    await world.server.patch("game_planets", ann.planet, { buildings, resources: riches });
    await refused(ann, "build", { building: "star_gate" }, /only be built on a colony/);

    await world.server.patch("game_planets", ann.planet, { home: false });
    await ann.mustOrder("build", { building: "star_gate" });
    await until(async () => (await roundNow()).gates[ann.planet]?.level === 1, { what: "level 1" });
    assert.match(
        (await ben.get(`/p/${ben.planet}/overview`)).text,
        /Ann's\s+star gate at\s+\[[\d:]+\] has level 1 of 2/,
    );
    await ann.mustOrder("build", { building: "star_gate" });
    await refused(ann, "build", { building: "star_gate" }, /every level/);
    const { winner, endedAt } = await until(
        async () => {
            const round = await roundNow();
            return round.endedAt > 0 && round;
        },
        { what: "the end of the round" },
    );
    assert.ok(endedAt <= Date.now());
    assert.equal(winner.id, "ann");
    assert.match((await ben.get(`/p/${ben.planet}/overview`)).text, /Round 1 is over: Ann/);
    await refused(ben, "build", { building: "metal_mine" }, /round is over/);

    const fame = await until(() => world.server.document("game_rounds", "1"), {
        seconds: 80,
        what: "the hall of fame",
    });
    assert.deepEqual(fame.winner.alliance.members, ["Ann"]);
    assert.equal(fame.commanders, 2);
    assert.equal(fame.players.length, 2);
    await until(() => ben.heard("toast", "Round 1 is over"), { what: "the news" });
    ben.close();
});

test("the next round is a new world with the old accounts", async () => {
    await world.server.run([DEPLOY, "--pirates", "3", "--new-round"]);
    const round = await roundNow();
    assert.equal(round.number, 2);
    assert.equal(round.preparing, false);
    assert.deepEqual(round.gates, {});
    const players = await world.server.all("game_players");
    assert.deepEqual(
        players.map(({ id }) => id),
        ["pirates"],
    );
    for (const gone of [
        "game_missions",
        "game_reports",
        "game_inbox",
        "game_alliances",
        "game_messages",
    ])
        assert.deepEqual(await world.server.all(gone), []);
    assert.equal((await world.server.all("game_planets")).length, 3);

    // Ann is still signed in.
    const old = await ann.get(`/p/${ann.planet}/overview`);
    assert.equal(old.status, 200);
    const form = await ann.open("/join");
    assert.match(form.text, /A new round, a new universe/);
    const strange = await ann.post("/join", { race: "nobody", character: "scout" });
    assert.equal(strange.status, 422);
    assert.equal((await ann.post("/join", { race: "zikk", character: "scout" })).status, 303);
    await ann.home();
    const player = await playerOf(ann);
    assert.equal(player.name, "Ann");
    assert.equal(player.race, "zikk");
    assert.deepEqual(player.research, {});
    assert.equal((await ann.post("/join", { race: "zikk", character: "scout" })).status, 422);
    await ann.mustOrder("build", { building: "metal_mine" });
    const ranking = (await ann.get(`/p/${ann.planet}/ranking`)).text;
    assert.match(ranking, /Hall of fame/);
    assert.match(ranking, /for \[ORB\] Orbital League/);

    const thief = new Commander(world.server, "Ben");
    await thief.open("/register");
    const taken = await thief.post("/register", {
        name: "Ben",
        password: "correct horse",
        race: "zikk",
        character: "scout",
    });
    assert.match(thief.error(taken), /taken/);
});

test("a round nobody has won is not cleared by mistake", async () => {
    await assert.rejects(world.server.run([DEPLOY, "--new-round"]), /nobody has won/);
    await assert.rejects(world.server.run([DEPLOY, "--opens", "+1 day"]), /opening time already/);
    assert.equal((await playerOf(ann)).name, "Ann");
    await world.server.run([DEPLOY, "--new-round", "--abandon", "--opens", "+1 day"]);
    const { number, opensAt } = await roundNow();
    assert.equal(number, 3);
    assert.ok(opensAt > Date.now() + 23 * 3_600_000);
    assert.equal((await world.server.document("game_rounds", "2")).winner, null);
});

test("nothing failed on the way", async () => assert.deepEqual(await failures(), []));
