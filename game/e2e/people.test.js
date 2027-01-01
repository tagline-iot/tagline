// Races, characters and pirate captains on the pages and in battle.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { spentOnLevels } from "../src/rules/score.js";
import { Commander } from "./commander.js";
import { until } from "./server.js";
import {
    failures,
    fleet,
    planetOf,
    playerOf,
    reportsOf,
    rich,
    useServer,
    world,
} from "./support.js";

useServer({ speed: 5000 });

const PASSWORD = "correct horse";

test("a new commander chooses a race and a character", async () => {
    const zed = new Commander(world.server, "Zed");
    const form = await zed.open("/register");
    for (const race of ["terran", "vorrak", "zikk", "sylith", "quorl", "axiom"])
        assert.match(form.text, new RegExp(`name="race"\\s+value="${race}"`));
    for (const [race, character, why] of [
        ["", "scout", /one of the races/],
        ["__proto__", "scout", /one of the races/],
        ["zikk", "king", /one of the characters/],
    ]) {
        const no = await zed.post("/register", {
            name: "Zed",
            password: PASSWORD,
            race,
            character,
        });
        assert.equal(no.status, 422);
        assert.match(zed.error(no), why);
    }
    const who = { race: "zikk", character: "scout" };
    assert.equal(
        (await zed.post("/register", { name: "Zed", password: PASSWORD, ...who })).status,
        303,
    );
    await zed.home();
    assert.equal((await planetOf(zed)).ownerFace, "zikk-scout");
    const page = await zed.get(`/p/${zed.planet}/commander`);
    assert.match(page.text, /Zikk, Scout/);
    assert.match(page.text, /\+20% flight speed/);
    assert.match(page.text, /Broodqueen Ixx/);
    assert.equal((await zed.post(`/p/${zed.planet}/identity`, who)).status, 422, "only once");
});

test("a commander from before there were races chooses one, and keeps the planet", async () => {
    const old = await Commander.register(world.server, "Oldie");
    await world.server.patch("game_players", old.id, { race: null, character: null });
    await world.server.patch("game_planets", old.planet, { ownerFace: null });
    assert.match((await old.get(`/p/${old.planet}/overview`)).text, /choose yours/);
    const page = await old.get(`/p/${old.planet}/commander`);
    assert.match(page.text, /You can choose once/);
    const who = { race: "axiom", character: "engineer" };
    assert.equal((await old.post(`/p/${old.planet}/identity`, who)).status, 303);
    assert.equal((await planetOf(old)).ownerFace, "axiom-engineer");
    assert.equal((await playerOf(old)).race, "axiom");
    assert.match((await old.get(`/p/${old.planet}/commander`)).text, /\+30% construction speed/);
});

test("pirates have captains, who fight in their own way", async () => {
    const eve = await rich("Eve", { cruiser: 200, espionage_probe: 10 });
    const planets = await world.server.all("game_planets");
    const pirates = planets.filter(({ data }) => data.ownerId === "pirates");
    assert.equal(pirates.length, 8);
    for (const { data } of pirates) assert.equal(data.ownerFace, `captain-${data.captain}`);
    const [{ id, data: hideout }] = pirates;

    const [galaxy, system] = id.split("-");
    const table = `/p/${eve.planet}/galaxy?view=table&galaxy=${galaxy}&system=${system}`;
    assert.ok((await eve.get(table)).text.includes(`face-${hideout.ownerFace}.png`));

    await eve.mustOrder("fleet", fleet("attack", id, { cruiser: 200 }));
    const report = await until(
        async () => (await reportsOf(eve)).find(({ data }) => data.kind === "battle"),
        { seconds: 40, what: "the battle" },
    );
    const shown = (await eve.get(`/p/${eve.planet}/reports/${report.id}`)).text;
    assert.match(shown, /face-terran-engineer/);
    assert.ok(shown.includes(`face-${hideout.ownerFace}`));
    assert.ok(shown.includes("<q>"));
    const [battle] = await world.server.all("game_battles");
    assert.equal(battle.data.defenderName, hideout.ownerName);
    eve.close();
});

test("a newcomer is protected, until they attack another commander", async () => {
    const [pat, quin] = [await rich("Pat", { cruiser: 50 }), await rich("Quin", { cruiser: 50 })];
    const day = Date.now() + 86_400_000;
    await world.server.patch("game_players", pat.id, { protectedUntil: day });

    const [galaxy, system] = pat.planet.split("-");
    const place = `/p/${quin.planet}/parts/place?at=${pat.planet}`;
    assert.match((await quin.get(place)).text, />protected</);
    assert.doesNotMatch((await quin.get(place)).text, />attack</);
    assert.match((await pat.get(`/p/${pat.planet}/overview`)).text, /<dt>Protected<\/dt>/);
    const table = `/p/${quin.planet}/galaxy?view=table&galaxy=${galaxy}&system=${system}`;
    assert.match((await quin.get(table)).text, />protected</);
    const attack = fleet("attack", pat.planet, { cruiser: 10 });
    const no = await quin.order("fleet", attack);
    assert.equal(no.status, 422);
    assert.match(quin.error(no), /still protected/);

    // Pirates are fair game.
    const planets = await world.server.all("game_planets");
    const { id: hideout } = planets.find(({ data }) => data.ownerId === "pirates");
    await world.server.patch("game_players", pat.id, { research: { computer_technology: 5 } });
    await pat.mustOrder("fleet", fleet("attack", hideout, { cruiser: 10 }));
    assert.equal((await playerOf(pat)).protectedUntil, day);
    const sent = await pat.mustOrder("fleet", fleet("attack", quin.planet, { cruiser: 10 }));
    assert.match(sent.text, /Your protection has ended/);
    assert.equal((await playerOf(pat)).protectedUntil, 0);
    await quin.mustOrder("fleet", attack);
    for (const one of [pat, quin]) one.close();
});

test("a commander learns from building and research, and levels make faster", async () => {
    const tia = await rich("Tia");
    assert.equal((await playerOf(tia)).experience, 0);
    const time = async () => {
        const { text } = await tia.get(`/p/${tia.planet}/commander`);
        return /\+(\d+)% construction speed[^]*?<\/dd>[^]*?Traits, with the level[^]*?\+(\d+)% construction speed/.exec(text);
    };
    assert.deepEqual((await time()).slice(1), ["2", "15"]);

    // Just short of level 3; a robot factory of level 6 costs 23,040.
    await world.server.patch("game_players", tia.id, { experience: 9000 });
    await tia.mustOrder("build", { building: "robot_factory" });
    await until(async () => (await planetOf(tia)).buildings.robot_factory === 6, { seconds: 40 });
    assert.equal((await playerOf(tia)).experience, 9000 + 23_040);
    await until(() => tia.heard("toast", "level 3"), { what: "the news" });
    assert.match((await tia.get(`/p/${tia.planet}/parts/level`)).text, /32,040 of 70,000/);
    assert.deepEqual((await time()).slice(1), ["2", "19"]);

    await tia.mustOrder("research", { tech: "energy_technology" });
    await until(async () => (await playerOf(tia)).research.energy_technology === 1, { seconds: 40 });
    assert.equal((await playerOf(tia)).experience, 9000 + 23_040 + 1200);

    // A player from before there were levels gets them with the next deployment.
    await world.server.patch("game_players", tia.id, { experience: null });
    await world.server.admin("POST", "/fn/game/game-seed", { systems: 8 });
    const { experience, research } = await playerOf(tia);
    const { buildings } = await planetOf(tia);
    assert.equal(experience, spentOnLevels(buildings) + spentOnLevels(research));
    tia.close();
});

test("signing up starts the protection", async () => {
    const rob = await Commander.register(world.server, "Rob");
    assert.ok((await playerOf(rob)).protectedUntil > Date.now() + 10 * 60_000);
});

test("nothing failed on the way", async () => assert.deepEqual(await failures(), []));
