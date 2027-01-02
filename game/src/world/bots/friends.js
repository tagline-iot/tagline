// A computer player among others: treaties, help for allies, and the market.
import { db, transaction } from "tagline:data";
import { bestOffer, CHARACTERS, relief, surplus } from "../../rules/bot.js";
import { fleetSlots, parseCoordinate, showCoordinate } from "../../rules/fleet.js";
import { isPact } from "../../rules/friends.js";
import { isAsked } from "../../rules/treaty-state.js";
import { isHostile } from "../../rules/missions.js";
import { entriesOf, negotiate } from "../diplomacy.js";
import { deal } from "../market.js";
import { recallFleet, sendFleet } from "../missions/send.js";
import { planetNow } from "../planets.js";
import { playerNow } from "../players.js";
import { BOTS, MISSIONS, OFFERS, refuse } from "../store.js";
import { firstOf, MINUTE } from "./common.js";
import { speak } from "./talk.js";

/** Answers a pact or an invitation, or returns null. */
export function decide(turn) {
    const { id, bot, player, random, now } = turn;
    const { peace } = CHARACTERS[bot.character];
    const asked = entriesOf(player.pacts).find(([, pact]) => isAsked(pact));
    if (asked) {
        const [who, { name }] = asked;
        const yes = !(bot.grudges[who] > now) && random() < peace;
        const what = yes ? "pact" : "endPact";
        const done = firstOf([
            [what, (tx) => negotiate(tx, { what, player: playerNow(tx, id, now), who: name, now })],
        ]);
        if (done) speak(turn, yes ? "pact" : "war", { to: who });
        return done;
    }
    const offered = entriesOf(player.peace).find(([, pact]) => isAsked(pact));
    if (offered) {
        const [who, { name }] = offered;
        // Who asks again and again hears the same for a while.
        const no = bot.grudges[who] > now || bot.declined?.[who] > now || random() >= peace;
        const what = no ? "endPeace" : "peace";
        const done = firstOf([
            [
                what,
                (tx) => {
                    negotiate(tx, { what, player: playerNow(tx, id, now), who: name, now });
                    if (no && !(bot.declined?.[who] > now))
                        tx.db.update(BOTS, id, { declined: { [who]: now + 60 * MINUTE } });
                },
            ],
        ]);
        if (done) speak(turn, no ? "war" : "peace", { to: who });
        return done;
    }
    const [invite] = entriesOf(player.invites);
    if (!invite) return null;
    const what = !player.alliance && random() < peace ? "apply" : "refuseInvite";
    return firstOf([
        [
            what,
            (tx) =>
                negotiate(tx, { what, player: playerNow(tx, id, now), alliance: invite[0], now }),
        ],
    ]);
}

// How long a fleet stays with an ally after the last threat.
const GUARD_MS = 2 * MINUTE;

/** Helps an ally with a pact who is attacked, and calls the help home later. */
export async function standBy({ id, player, universe, now }) {
    const partners = entriesOf(player.pacts).filter(([, pact]) => isPact(pact));
    const own = await db.query(MISSIONS, { where: [["ownerId", "==", id]], limit: 50 });
    const threats = [];
    for (const [who] of partners.slice(0, 5)) {
        const { docs } = await db.query(MISSIONS, {
            where: [["targetOwnerId", "==", who]],
            limit: 50,
        });
        threats.push(
            ...docs
                .map(({ data }) => data)
                .filter(
                    (data) => isHostile(data) && data.type !== "spy" && data.status === "outbound",
                ),
        );
    }
    const helping = own.docs.filter(
        ({ data }) => data.type === "defend" && data.status !== "returning",
    );
    const idle = helping.find(
        ({ data }) =>
            data.status === "holding" &&
            !data.battle &&
            data.arrivesAt < now - GUARD_MS * universe.botPace &&
            !threats.some(({ to }) => to === data.to),
    );
    if (idle)
        return firstOf([["recall", (tx) => recallFleet(tx, { missionId: idle.id, player, now })]]);
    const threat = threats.find(
        ({ to, ownerId }) => ownerId !== id && !helping.some(({ data }) => data.to === to),
    );
    if (!threat || player.fleets >= fleetSlots(player)) return null;
    return firstOf([
        [
            `defend ${threat.to}`,
            (tx) => {
                const { planet } = planetNow(tx, player.home, universe, now);
                const units = relief(planet.units);
                if (!units) refuse("There is nothing to send.");
                const to = showCoordinate(parseCoordinate(threat.to));
                const { mission } = sendFleet(tx, {
                    planetId: player.home,
                    player: playerNow(tx, id, now),
                    type: "defend",
                    to,
                    units,
                    percent: 100,
                    universe,
                    now,
                });
                if (mission.arrivesAt > threat.arrivesAt) refuse("It would come too late.");
            },
        ],
    ]);
}

/** Takes a good offer on the market, or makes one. */
export async function trade({ id, player, universe, now }) {
    const { docs } = await db.query(OFFERS, { orderBy: ["at", "desc"], limit: 50 });
    const { home } = player;
    const stores = transaction((tx) => planetNow(tx, home, universe, now).planet.resources);
    const order = (what, more) => [
        `${what} trade`,
        (tx) =>
            deal(tx, {
                what,
                ...more,
                planetId: home,
                player: playerNow(tx, id, now),
                universe,
                now,
            }),
    ];
    const good = bestOffer(
        docs.filter(({ data }) => data.sellerId !== id),
        stores,
    );
    if (good) return firstOf([order("take", { offer: good.id })]);
    const open = docs.filter(({ data }) => data.sellerId === id);
    // An offer nobody took for long is taken back; the goods are wanted elsewhere.
    const old = open.find(({ data }) => data.at < now - 20 * MINUTE);
    if (old) return firstOf([order("withdraw", { offer: old.id })]);
    const extra = open.length < 2 && surplus(stores);
    return extra ? firstOf([order("offer", extra)]) : null;
}
