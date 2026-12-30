// Pages in a real browser: that htmx puts answers where they belong, and that
// pages change by themselves. Skipped where there is no Firefox.
import assert from "node:assert/strict";
import { afterAll, beforeAll, test } from "bun:test";
import { Browser, FIREFOX } from "./browser.js";
import { until } from "./server.js";
import { failures, useServer, world } from "./support.js";

useServer({ speed: 1000 });

const inBrowser = test.skipIf(!FIREFOX);
let browser;
beforeAll(async () => {
    if (FIREFOX) browser = await Browser.start();
    else console.log("skipped: no Firefox; set FIREFOX to its path");
});
afterAll(() => browser?.stop());

async function signUp(name) {
    const tab = await browser.tab();
    tab.base = `${world.server.url}/fn/game/game`;
    await tab.open(`${tab.base}/register`);
    await tab.type("[name=name]", name);
    await tab.type("[name=password]", "correct horse");
    await tab.click("form button");
    await until(() => tab.text("#menu").catch(() => null), { what: "the first page" });
    tab.planet = await tab.run("return location.pathname.match(/\\/p\\/([\\d-]+)/)[1]");
    return tab;
}
/** Waits until htmx has nothing in hand: until then new content does not react yet. */
const quiet = (tab) =>
    until(() =>
        tab.run(
            `return !document.querySelector(".htmx-request, .htmx-added, .htmx-swapping, .htmx-settling")`,
        ),
    );
/** Waits until `selector` shows `text`. */
async function shows(tab, selector, text, seconds = 15) {
    await until(async () => (await tab.text(selector))?.includes(text), {
        seconds,
        what: `${selector} to show "${text}"`,
    });
    await quiet(tab);
}
async function go(tab, page, title) {
    await tab.click("#menu a", page);
    await shows(tab, "#main", title);
}
async function say(tab, text) {
    await tab.type("#chat-text", text);
    await tab.click("#chat-form button");
    await shows(tab, ".log", text);
}

inBrowser("every page stays as it was loaded", async () => {
    const tab = await signUp("Nova");
    await world.server.patch("game_planets", tab.planet, {
        units: { light_fighter: 100, small_cargo: 5, rocket_launcher: 3 },
        buildings: { shipyard: 4, robot_factory: 3, solar_plant: 9, research_lab: 3 },
        resources: { metal: 90000, crystal: 90000, deuterium: 90000 },
    });
    // The first click is on the page that is open: it must not still show the old stores.
    await tab.open(await tab.run("return location.href"));
    const pages = await tab.run(
        `return [...document.querySelectorAll("#menu > a")].map((link) => link.innerText)`,
    );
    assert.equal(pages.length, 10);
    // Everything that is on the page has to be there a while later, whether
    // the page came by a click or by its address.
    const parts = `return [...document.querySelectorAll("#main h2, #main form, #menu > a, .hud, .log")]
        .map((element) => element.tagName + " " + element.innerText.slice(0, 12))`;
    for (const page of pages) {
        await tab.click("#menu a", page);
        await until(async () => (await tab.text("#menu a[aria-current]")) === page, { what: page });
        for (const how of ["click", "address"]) {
            if (how === "address") await tab.open(await tab.run("return location.href"));
            await quiet(tab);
            const before = await tab.run(parts);
            assert.ok(before.length > 11, `${page}: ${before}`);
            await Bun.sleep(700);
            assert.deepEqual(await tab.run(parts), before, `${page} by ${how}`);
        }
    }
    await tab.close();
});

inBrowser("a fleet is sent with the form, and the page follows it", async () => {
    const tab = await signUp("Rigel");
    await world.server.patch("game_planets", tab.planet, {
        units: { light_fighter: 100 },
        resources: { metal: 0, crystal: 0, deuterium: 90000 },
    });
    await go(tab, "Galaxy", "System");
    await tab.click(".actions a", "attack");
    await shows(tab, "#fleet-form", "Launch");
    await tab.type("[name='ship.light_fighter']", "60");
    await until(async () => /Flight \d+/.test(await tab.text("#estimate")), {
        what: "the estimate",
    });
    await tab.type("[name=to]", "");
    await until(async () => (await tab.text("#estimate")) === "", { what: "no estimate" });
    assert.ok(await tab.text("#fleet-form"));
    await tab.type("[name=to]", "1:1:13");
    await tab.click("#fleet-form button", "");
    await shows(tab, "#main", "The fleet is on its way");
    await shows(tab, ".missions", "Attack");
    await shows(tab, "#main", "No fleets in the air", 40);
    assert.ok(await tab.text("#fleet-form"));
    await tab.close();
});

inBrowser("two commanders chat, and see each other come and go", async () => {
    const [ann, ben] = [await signUp("Ann"), await signUp("Ben")];
    await go(ann, "Chat", "Commanders");
    const mark = (id) =>
        ann.run(`return document.querySelector("[sse-swap=status-${id}] i")?.className`);
    await until(async () => (await mark("ben")) === "online", { what: "Ben to be online" });

    await go(ben, "Chat", "Commanders");
    await say(ann, "Hello <i>Ben</i>");
    await shows(ben, ".log", "Hello <i>Ben</i>");
    // The page has it already, and the stream sends the latest events again.
    await ben.open(await ben.run("return location.href"));
    await Bun.sleep(1000);
    assert.equal(await ben.run(`return document.querySelectorAll(".log li").length`), 1);

    // A private message reaches Ben on another page.
    await go(ben, "Overview", "Construction");
    await ann.click(".commanders a", "Ben");
    await shows(ann, ".chat h2", "Ben");
    await say(ann, "Peace?");
    await shows(ben, "#toasts", "Peace?");
    await shows(ben, "#menu .badge", "1");
    await ben.click("#toasts a", "answer");
    await shows(ben, ".log", "Peace?");
    await until(async () => (await ben.text("#menu .badge")) === null, { what: "no badge" });
    assert.equal(await ben.run(`return document.querySelectorAll("#menu").length`), 1);
    await say(ben, "Agreed.");
    await shows(ann, ".log", "Agreed.");
    if (process.env.GAME_SHOTS) {
        await ann.screenshot(`${process.env.GAME_SHOTS}/chat-private.png`);
        await go(ann, "Chat", "Everyone");
        await ann.screenshot(`${process.env.GAME_SHOTS}/chat.png`);
        await go(ann, "Galaxy", "System");
        await ann.screenshot(`${process.env.GAME_SHOTS}/galaxy.png`);
        await go(ann, "Chat", "Everyone");
    }

    await ben.close();
    await until(async () => (await mark("ben")) === "offline", { what: "Ben to be offline" });
    await ann.close();
});

inBrowser("no script failed, and no function", async () => {
    assert.deepEqual(browser.errors, []);
    assert.deepEqual(await failures(), []);
});
