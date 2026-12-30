// Races, characters and pirate captains on the pages and in battle.
import assert from "node:assert/strict";
import { test } from "bun:test";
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

test("nothing failed on the way", async () => assert.deepEqual(await failures(), []));
