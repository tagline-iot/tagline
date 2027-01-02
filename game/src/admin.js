// The settings of the game, for the administrator of the server. This is a
// function of its own, deployed without --public: the server lets only its
// admin login through, and no account of the game can reach it.
import { db, transaction } from "tagline:data";
import { Router } from "tagline:http";
import { csrf, htmx } from "tagline:htmx";
import { secrets } from "tagline:secrets";
import { readForm } from "./rules/settings.js";
import { AdminPage } from "./views/admin.js";
import { pushedFrom } from "./views/pushed.js";
import { versioned } from "./web/assets.js";
import { rosterOf } from "./world/bots/roster.js";
import { tellWorld } from "./world/live.js";
import { rebuildMap } from "./world/map.js";
import { roundOf } from "./world/rounds.js";
import { PIRATES, PLANETS, PLAYERS, Refusal, universeOf } from "./world/store.js";
import { tune } from "./world/tune.js";

const app = new Router();
app.use(htmx(), csrf({ secret: () => secrets.require("game-csrf") }), versioned);

async function every(collection) {
    const docs = [];
    let cursor;
    do {
        const page = await db.query(collection, { limit: 100, cursor });
        docs.push(...page.docs);
        cursor = page.cursor;
    } while (cursor);
    return docs;
}

async function show(req, more = {}) {
    const [planets, players] = [await every(PLANETS), await every(PLAYERS)];
    const { universe, round, roster } = transaction((tx) => ({
        universe: universeOf(tx),
        round: roundOf(tx),
        roster: rosterOf(tx, Date.now()),
    }));
    const bots = roster.length;
    const facts = {
        game: `/fn/${req.context.tenant}/game/`,
        round: round.number,
        people: players.filter(({ id, data }) => id !== PIRATES && !data.bot).length,
        roster,
        planets: planets.length,
        pirates: planets.filter(({ data }) => data.ownerId === PIRATES).length,
    };
    return AdminPage(req, { values: { ...universe, bots }, facts, ...more });
}

app.get("/", (req) => show(req, { saved: req.query.saved !== undefined }));

app.post("/", async (req, res) => {
    const { values, errors } = readForm(req.body);
    const again = async (more) => res.status(422).send(await show(req, { values, ...more }));
    if (Object.keys(errors).length > 0)
        return again({ errors, error: "Nothing was saved: some values do not fit." });
    let moved;
    try {
        moved = transaction((tx) =>
            tune(tx, values, { now: Date.now(), show: pushedFrom(req.context) }),
        );
    } catch (error) {
        if (!(error instanceof Refusal)) throw error;
        return again({ error: `Nothing was saved. ${error.message}` });
    }
    if (moved) {
        const planets = await every(PLANETS);
        transaction((tx) => {
            rebuildMap(tx, planets);
            tellWorld(tx, "map");
        });
    }
    return res.redirect(303, req.url("/?saved"));
});

export const handler = app.handler();
