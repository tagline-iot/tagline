// Star Settlers: the web app. One function answers every page, form and
// fragment under /fn/<tenant>/game/; the tasks of the workflows, the
// triggers and the jobs are functions of their own, in tasks/.
//
//   GET  /login, /register          sign in, sign up
//   GET  /p/:planet/:page           a page (views/layout.js, PAGES); htmx gets #main alone
//   GET  /p/:planet/parts/:part     one live part of a page
//   POST /p/:planet/...             an order; answers with the page after it
//
// What a player may do is decided in world/, in one transaction per order; a
// Refusal there becomes a message on the page here.
import { transaction } from "tagline:data";
import { html } from "tagline:html";
import { HttpError, Router } from "tagline:http";
import { csrf, htmx, render } from "tagline:htmx";
import { secrets } from "tagline:secrets";
import { flightTime, fuelFor, parseCoordinate } from "./rules/fleet.js";
import { SHIPS } from "./rules/objects.js";
import { RESOURCES } from "./rules/resources.js";
import { JoinRound, Main, PAGES, Shell, SignIn } from "./views/layout.js";
import * as chartViews from "./views/chart.js";
import * as chatViews from "./views/chat.js";
import { CommanderPage, Level } from "./views/commander.js";
import { DiplomacyPage, Standing } from "./views/diplomacy.js";
import { MarketPage, Offers } from "./views/market.js";
import { NotShaken, ToConquer } from "./views/loyalty.js";
import * as planetViews from "./views/planet.js";
import * as spaceViews from "./views/space.js";
import { Orders } from "./views/standing.js";
import { Relations, WarMark } from "./views/relations.js";
import { Notice } from "./views/toasts.js";
import { versioned } from "./web/assets.js";
import { checkPassword, hashPassword, session, signedIn, signIn, signOut } from "./web/auth.js";
import {
    loadAlliance,
    loadCommanders,
    loadConversations,
    loadDiplomacy,
    loadFlights,
    loadHistory,
    loadLog,
    loadMap,
    loadMissions,
    loadOffers,
    loadPeer,
    loadPlace,
    loadRanking,
    loadReports,
    loadSystem,
    loadView,
    NoSuchPlanet,
    openReport,
    planetAt,
} from "./web/model.js";
import { raiseAlarm } from "./world/alarm.js";
import { say } from "./world/chat.js";
import { negotiate } from "./world/diplomacy.js";
import { deal } from "./world/market.js";
import { recallFleet, sendFleet } from "./world/missions/send.js";
import { cancelBuilding, orderBuilding, orderUnits, renamePlanet } from "./world/planets.js";
import { chooseIdentity, orderResearch, join, playerNow, register } from "./world/players.js";
import { whoIsThere } from "./world/presence.js";
import { changeOrder, giveOrder, ordersOf, pauseAfterRecall } from "./world/standing.js";
import { mustRun, roundOf } from "./world/rounds.js";
import { PLAYERS, read, Refusal, universeOf } from "./world/store.js";

const app = new Router();
app.use(htmx(), csrf({ secret: () => secrets.require("game-csrf") }), versioned, session);

// --- Accounts --------------------------------------------------------------------

app.get("/login", (req, res) => (req.playerId ? res.redirect(req.url("/")) : SignIn(req)));

app.post("/login", async (req, res) => {
    const { name, password } = req.body ?? {};
    const id = await checkPassword(name, password);
    if (!id) return res.status(422).send(SignIn(req, { name, error: "Wrong name or password." }));
    await signIn(req, res, id);
    return res.redirect(303, req.url("/"));
});

app.get("/register", (req) => SignIn(req, { mode: "register", round: transaction(roundOf) }));

app.post("/register", async (req, res) => {
    const { name, password, race, character } = req.body ?? {};
    const again = (error) =>
        res.status(422).send(SignIn(req, { mode: "register", name, race, character, error }));
    if (String(password ?? "").length < 8) return again("A password has at least 8 characters.");
    const hash = await hashPassword(String(password));
    try {
        const player = transaction((tx) =>
            register(tx, {
                name,
                hash,
                race,
                character,
                universe: universeOf(tx),
                now: Date.now(),
            }),
        );
        await signIn(req, res, player.id);
    } catch (error) {
        if (error instanceof Refusal) return again(error.message);
        throw error;
    }
    return res.redirect(303, req.url("/"));
});

app.post("/logout", (req, res) => {
    signOut(req, res);
    return res.redirect(303, req.url("/login"));
});

app.use(signedIn);

// An account outlives the round; whoever has none of its planets joins first.
const isIn = (id) => transaction((tx) => read(tx, PLAYERS, id)) !== null;

app.get("/join", (req, res) =>
    isIn(req.playerId)
        ? res.redirect(req.url("/"))
        : JoinRound(req, { round: transaction(roundOf) }),
);

app.post("/join", (req, res) => {
    const { race, character } = req.body ?? {};
    try {
        transaction((tx) => {
            const id = req.playerId;
            join(tx, { id, race, character, universe: universeOf(tx), now: Date.now() });
        });
    } catch (error) {
        if (!(error instanceof Refusal)) throw error;
        const round = transaction(roundOf);
        res.status(422);
        return JoinRound(req, { round, race, character, error: error.message });
    }
    return res.redirect(303, req.url("/"));
});

app.use((req, res, next) => {
    if (isIn(req.playerId)) return next();
    if (!req.htmx.request) return res.redirect(303, req.url("/join"));
    res.hx.redirect(req.url("/join"));
    return "";
});

app.get("/", (req, res) => {
    const { player } = loadView(req.playerId);
    return res.redirect(req.url(`/p/${player.home}/overview`));
});

// --- Pages --------------------------------------------------------------------

/** Per page: what it needs besides the planet, and how it looks. */
const CONTENT = {
    overview: {
        load: async (view) => ({
            missions: await loadMissions(view.player.id),
            rank: await rankOf(view.player.id),
            ...(await loadAlliance(view)),
        }),
        show: (req, view) =>
            planetViews.Overview(req, { ...view, fleets: spaceViews.Fleets(req, view) }),
    },
    buildings: { show: planetViews.Buildings },
    research: { show: planetViews.Research },
    shipyard: { show: planetViews.Shipyard },
    defense: { show: planetViews.Defense },
    fleet: {
        load: async (view) => ({
            missions: await loadMissions(view.player.id),
            ...(await loadOrders(view)),
        }),
        show: (req, view) =>
            spaceViews.FleetPage(req, { ...view, fleets: spaceViews.Fleets(req, view) }),
    },
    galaxy: {
        load: async (view) => {
            if (view.query.view === "table") return loadSystem(view);
            return { ...(await loadMap(view)), ...(await loadFlights(view)) };
        },
        show: spaceViews.GalaxyPage,
    },
    diplomacy: { load: loadDiplomacy, show: DiplomacyPage },
    market: {
        load: async (view) => ({
            missions: await loadMissions(view.player.id),
            ...(await loadOffers()),
        }),
        show: (req, view) => MarketPage(req, { ...view, fleets: spaceViews.Fleets(req, view) }),
    },
    chat: { load: loadChat, show: chatViews.Chat },
    reports: {
        load: (view) => loadReports(view.player.id),
        show: spaceViews.Reports,
    },
    ranking: { load: loadPoints, show: spaceViews.Ranking },
    commander: { show: CommanderPage },
};

const loadOrders = async ({ player, now }) => ({ orders: await ordersOf(player, now) });

async function loadPoints() {
    return {
        ranking: await loadRanking(),
        history: await loadHistory(),
        ...(await whoIsThere()),
    };
}

async function loadChat(view) {
    const log = await loadLog(view);
    const rooms = loadConversations(view);
    // The conversation on the page has just been read.
    const unread = rooms.conversations.reduce((sum, one) => sum + one.unread, 0);
    return { ...log, ...rooms, ...(await loadCommanders()), unread };
}

async function rankOf(playerId) {
    const ranking = await loadRanking();
    const index = ranking?.players.findIndex(({ id }) => id === playerId) ?? -1;
    return index < 0 ? null : index + 1;
}

/** Answers with a page: #main for htmx, the whole document otherwise. */
async function showPage(req, res, page, messages) {
    const view = { ...loadView(req.playerId, req.params.planet), page, query: req.query };
    view.draft = messages?.draft;
    const { load, show } = CONTENT[page];
    Object.assign(view, await load?.(view));
    return send(req, res, view, show(req, view), messages);
}

function send(req, res, view, body, messages) {
    view.hud = planetViews.Hud(req, view);
    const main = Main(req, view, body, messages);
    return render(req, res, { fragment: main, page: () => Shell(req, view, main) });
}

app.get("/p/:planet/reports/:report", async (req, res) => {
    const view = { ...loadView(req.playerId, req.params.planet), page: "reports" };
    Object.assign(view, await openReport(req.playerId, req.params.report));
    // How loyal the planet of a battle is by now.
    const place = view.battle && parseCoordinate(view.battle.planetId);
    view.target = place ? await planetAt(place) : null;
    return send(req, res, view, spaceViews.Report(req, view));
});

/**
 * Answers a page or part with `show()`. If the player does not hold its
 * planet, most likely lost to a conqueror, the reports of the homeworld open
 * instead: they say what happened.
 */
async function onOwnPlanet(req, res, show) {
    try {
        return await show();
    } catch (error) {
        if (!(error instanceof NoSuchPlanet)) throw error;
        const { player } = loadView(req.playerId);
        const reports = req.url(`/p/${player.home}/reports`);
        if (!req.htmx.request) return res.redirect(reports);
        // A whole page: a part has only its own place to put an answer.
        res.hx.redirect(reports);
        return "";
    }
}

/** The parts of pages that load themselves again when something happened. */
const PARTS = {
    hud: { show: planetViews.Hud },
    queues: { show: planetViews.Queues },
    buildings: { show: planetViews.Buildings },
    research: { show: planetViews.Research },
    fleets: {
        load: async (view) => ({ missions: await loadMissions(view.player.id) }),
        show: spaceViews.Fleets,
    },
    orders: { load: loadOrders, show: Orders },
    reports: {
        load: (view) => loadReports(view.player.id),
        show: spaceViews.Reports,
    },
    ranking: { load: loadPoints, show: spaceViews.RankingPanel },
    galaxy: { load: loadSystem, show: spaceViews.Galaxy },
    map: { load: loadMap, show: chartViews.Planets },
    flights: { load: loadFlights, show: chartViews.Flights },
    room: { show: spaceViews.Room },
    place: { load: loadPlace, show: spaceViews.Place },
    standing: { load: loadDiplomacy, show: Standing },
    offers: { load: loadOffers, show: Offers },
    log: { load: loadLog, show: chatViews.Log },
    conversations: { load: loadConversations, show: chatViews.Conversations },
    commanders: { load: loadCommanders, show: chatViews.Commanders },
    launch: { show: spaceViews.Launch },
    level: { show: Level },
    relations: { show: Relations },
    war: { show: WarMark },
    unread: { show: chatViews.Unread },
    unseen: { show: spaceViews.Unseen },
};

app.get("/p/:planet/parts/:part", async (req, res) => {
    const part = Object.hasOwn(PARTS, req.params.part) ? PARTS[req.params.part] : null;
    if (!part) throw new HttpError(404, "no such part");
    return onOwnPlanet(req, res, async () => {
        const view = { ...loadView(req.playerId, req.params.planet), query: req.query };
        Object.assign(view, await part.load?.(view));
        return part.show(req, view);
    });
});

app.get("/p/:planet/:page", (req, res) => {
    if (!Object.hasOwn(PAGES, req.params.page)) throw new HttpError(404, "no such page");
    return onOwnPlanet(req, res, () => showPage(req, res, req.params.page));
});

// --- Orders --------------------------------------------------------------------

/** Who orders, where and when. `always`: also before the round opens and after its end. */
function orderOf(tx, req, { always = false } = {}) {
    const now = Date.now();
    if (!always) mustRun(tx, now);
    const player = playerNow(tx, req.playerId, now);
    if (!player) throw new HttpError(401, "sign in again");
    return { planetId: req.params.planet, player, universe: universeOf(tx), now };
}

/**
 * A route that gives one order. `give(tx, order, req)` runs in a transaction
 * and may return a message; a Refusal it throws undoes everything and is
 * shown as the error.
 */
function order(path, page, give, options) {
    app.post(`/p/:planet/${path}`, async (req, res) => {
        const back = typeof page === "function" ? page(req) : page;
        try {
            const notice = transaction((tx) => give(tx, orderOf(tx, req, options), req));
            return await showPage(req, res, back, { notice });
        } catch (error) {
            if (!(error instanceof Refusal)) throw error;
            res.status(422);
            return showPage(req, res, back, { error: error.message, draft: req.body });
        }
    });
}

order("build", "buildings", (tx, to, req) =>
    orderBuilding(tx, { ...to, building: req.body?.building }),
);
order("cancel", "buildings", (tx, to, req) =>
    cancelBuilding(tx, { ...to, itemId: req.body?.item }),
);
order("research", "research", (tx, to, req) => orderResearch(tx, { ...to, tech: req.body?.tech }));
// Answered with a new document: the header shows who the player is.
app.post("/p/:planet/identity", async (req, res) => {
    const { race, character } = req.body ?? {};
    try {
        transaction((tx) =>
            chooseIdentity(tx, { ...orderOf(tx, req, { always: true }), race, character }),
        );
    } catch (error) {
        if (!(error instanceof Refusal)) throw error;
        res.status(422);
        return showPage(req, res, "commander", { error: error.message });
    }
    return res.redirect(303, req.url(`/p/${req.params.planet}/commander`));
});

order("rename", "overview", (tx, to, req) => renamePlanet(tx, { ...to, name: req.body?.name }), {
    always: true,
});

order(
    "yard",
    (req) => (req.body?.page === "defense" ? "defense" : "shipyard"),
    (tx, to, req) =>
        orderUnits(tx, { ...to, unit: req.body?.unit, count: Number(req.body?.count) }),
);

// `what` names the step: world/diplomacy.js and world/market.js have the lists.
order(
    "diplomacy",
    "diplomacy",
    (tx, to, { body }) =>
        negotiate(tx, {
            what: body?.what,
            who: body?.who,
            tag: body?.tag,
            name: body?.name,
            alliance: body?.alliance,
            ...to,
        }),
    { always: true },
);
order("market", "market", (tx, to, { body }) =>
    deal(tx, {
        what: body?.what,
        offer: body?.offer,
        give: body?.give,
        amount: body?.amount,
        want: body?.want,
        price: body?.price,
        ...to,
    }),
);

order("recall", "fleet", (tx, to, req) => {
    const missionId = String(req.body?.mission);
    recallFleet(tx, { ...to, missionId });
    return pauseAfterRecall(tx, { ...to, missionId })
        ? "The fleet turns around. Its standing order is paused."
        : "The fleet turns around.";
});

order("repeat", "fleet", (tx, to, { body }) => {
    const keep = countsOf(body, "keep", RESOURCES);
    giveOrder(tx, { ...to, ...fleetForm(body), keep, every: Number(body?.every || 0) });
    return "The standing order is given.";
});
order("standing", "fleet", (tx, to, { body }) =>
    changeOrder(tx, { ...to, id: body?.id, what: body?.what }),
);

function launch(tx, to, req) {
    const { mission, exposed } = sendFleet(tx, { ...to, ...fleetForm(req.body) });
    raiseAlarm(tx, mission, to.now);
    const sent = `The fleet is on its way to ${mission.toName}.`;
    return exposed ? `${sent} Your protection has ended.` : sent;
}

order("fleet", "fleet", launch);

/**
 * The same from the window over a page. The page stays as it is: the answer
 * empties the window, which closes it, or says there what is wrong.
 */
app.post("/p/:planet/launch", (req, res) => {
    try {
        return Notice(transaction((tx) => launch(tx, orderOf(tx, req), req)));
    } catch (error) {
        if (!(error instanceof Refusal)) throw error;
        res.status(422);
        res.hx.retarget("#modal .problem").reswap("innerHTML");
        return html`${error.message}`;
    }
});

/** The fleet form's fields: "ship.<id>" and "cargo.<resource>" hold counts. */
const countsOf = (body, prefix, names) =>
    Object.fromEntries(names.map((name) => [name, Number(body?.[`${prefix}.${name}`] || 0)]));

function fleetForm(body = {}) {
    return {
        type: body?.type,
        to: body?.to,
        percent: Number(body?.percent ?? 100),
        units: countsOf(body, "ship", SHIPS),
        cargo: countsOf(body, "cargo", RESOURCES),
    };
}

/** A chat message. Answers with the form alone: the message comes on the stream. */
app.post("/p/:planet/say", (req, res) => {
    const view = { ...loadView(req.playerId, req.params.planet), query: req.query };
    Object.assign(view, loadPeer(view));
    const { text } = req.body ?? {};
    try {
        transaction((tx) =>
            say(tx, {
                player: view.player,
                to: view.peer?.id,
                text,
                now: Date.now(),
                show: (message) => String(chatViews.Message(message)),
                notify: (message, to) => String(chatViews.MessageToast(req, message, to)),
            }),
        );
    } catch (error) {
        if (!(error instanceof Refusal)) throw error;
        res.status(422);
        return chatViews.ChatForm(req, view, { text, error: error.message });
    }
    return chatViews.ChatForm(req, view, { sent: true });
});

/** Fuel and time of the flight in the form, while the player fills it in. */
app.post("/p/:planet/estimate", async (req) => {
    const { planet, player, universe, now } = loadView(req.playerId, req.params.planet);
    const { type, to, units, percent } = fleetForm(req.body);
    const target = parseCoordinate(to);
    const prize = ["attack", "conquer"].includes(type) && target ? await planetAt(target) : null;
    const Advice = type === "conquer" ? ToConquer : NotShaken;
    const notes = html`${spaceViews.NoRoom({ type, player })}
    ${prize && !prize.home && prize.ownerId !== player.id && Advice(prize, { universe, now })}`;
    const chosen = Object.values(units).some((count) => count > 0);
    if (!target || !chosen || !(percent >= 10 && percent <= 100)) return notes;
    const { research, traits } = player;
    const estimate = spaceViews.Estimate({
        units,
        research,
        traits,
        fuel: fuelFor(planet, target, units, research, percent, traits),
        flightMs: flightTime(planet, target, units, research, percent, universe, traits),
    });
    return html`${notes}${estimate}`;
});

export const handler = app.handler();
