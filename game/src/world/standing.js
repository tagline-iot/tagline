// Standing orders in the database (rules/standing.js says what they are).
//
//   game_orders/<uuid> = { ownerId, from, to, type, units, cargo, keep, percent, every,
//                          targetOwnerId   whose planet the target was when it was given
//                          missionId       its last fleet
//                          lastAt, flights
//                          nextAt          when to look again; 0 while it is paused
//                          problem }       why it is paused or was refused
//
// The schedule game-orders (tasks/orders.js) looks at those whose time has come.
// A fleet is sent as by hand, by the same function with the same rules, and
// only while the one before is not in the air any more.
import { randomUUID } from "tagline:crypto";
import { db, transaction } from "tagline:data";
import { fleetSlots, parseCoordinate, planetId, showCoordinate } from "../rules/fleet.js";
import { lacking, mayLaunchAt, MOST_ORDERS, orderProblem } from "../rules/standing.js";
import { raiseAlarm } from "./alarm.js";
import { tell } from "./live.js";
import { objection, sendFleet } from "./missions/send.js";
import { ownPlanet, placeOf, planetNow } from "./planets.js";
import { playerNow } from "./players.js";
import { report } from "./reports.js";
import { BATTLES, MISSIONS, ORDERS, PLANETS, read, refuse, Refusal, universeOf } from "./store.js";

// Between two looks at an order that waits for something.
const AGAIN_MS = 10_000;

const ownedBy = (playerId) => ({ where: [["ownerId", "==", playerId]], limit: MOST_ORDERS });

/** Refuses a target that the mission cannot go to now. */
function checkTarget(tx, { type, to, units }, { player, universe, now }) {
    // Recyclers wait for debris.
    if (type === "recycle") return null;
    const target = parseCoordinate(to);
    const planet = read(tx, PLANETS, to);
    const no = objection(tx, { type, player, units, target, planet, universe, now });
    if (no) refuse(no);
    return planet.ownerId;
}

export function giveOrder(tx, { planetId: from, player, universe, now, ...fields }) {
    ownPlanet(tx, from, player.id, universe, now);
    const no = orderProblem({ ...fields, from }, player);
    if (no) refuse(no);
    if (tx.db.query(ORDERS, ownedBy(player.id)).docs.length >= MOST_ORDERS)
        refuse(`You can have ${MOST_ORDERS} standing orders.`);
    const { type, cargo, keep, percent, every } = fields;
    const units = Object.fromEntries(Object.entries(fields.units).filter(([, count]) => count > 0));
    const to = planetId(parseCoordinate(fields.to));
    const targetOwnerId = checkTarget(tx, { type, to, units }, { player, universe, now });
    tx.db.create(ORDERS, randomUUID(), {
        ...{ ownerId: player.id, from, to, type, units, cargo, keep, percent, every },
        ...{ targetOwnerId, missionId: null, lastAt: 0, flights: 0 },
        ...{ givenAt: now, nextAt: now, problem: null },
    });
    tell(tx, player.id, "orders");
}

function ownOrder(tx, id, playerId) {
    const order = read(tx, ORDERS, String(id));
    if (order?.ownerId !== playerId) refuse("That standing order is gone.");
    return order;
}

/** Pauses, resumes or deletes an order. */
export function changeOrder(tx, { id, what, player, universe, now }) {
    const order = ownOrder(tx, id, player.id);
    if (what === "delete") tx.db.delete(ORDERS, id);
    else if (what === "pause") tx.db.update(ORDERS, id, { nextAt: 0, problem: null });
    else if (what === "resume") {
        ownPlanet(tx, order.from, player.id, universe, now);
        const targetOwnerId = checkTarget(tx, order, { player, universe, now });
        // What the last fleet met does not count any more.
        const missionId = read(tx, MISSIONS, order.missionId ?? "-") ? order.missionId : null;
        tx.db.update(ORDERS, id, { targetOwnerId, missionId, nextAt: now, problem: null });
    } else refuse("There is no such order.");
    tell(tx, player.id, "orders");
}

/** Whoever calls a fleet back does not want it to leave again at once. */
export function pauseAfterRecall(tx, { missionId, player }) {
    const id = read(tx, MISSIONS, missionId)?.standing;
    if (!id || read(tx, ORDERS, id)?.ownerId !== player.id) return false;
    tx.db.update(ORDERS, id, { nextAt: 0, problem: "You called its fleet back." });
    tell(tx, player.id, "orders");
    return true;
}

/** Pauses an order that would do harm, and says so. */
function stop(tx, id, order, problem, now) {
    tx.db.update(ORDERS, id, { nextAt: 0, problem });
    report(tx, `${id}-stopped-${now}`, order.ownerId, {
        kind: "orders",
        title: `A standing order (${order.type} to ${showCoordinate(parseCoordinate(order.to))}) is paused: ${problem}`,
        at: now,
    });
    tell(tx, order.ownerId, "orders");
    return "paused";
}

function putOff(tx, id, order, problem, until) {
    tx.db.update(ORDERS, id, { nextAt: until, problem });
    if (problem !== order.problem) tell(tx, order.ownerId, "orders");
    return null;
}

/** Why an order must not go on, or null. */
function danger(tx, order) {
    if (read(tx, PLANETS, order.from)?.ownerId !== order.ownerId)
        return "its planet is not yours any more.";
    if (order.type !== "recycle" && read(tx, PLANETS, order.to)?.ownerId !== order.targetOwnerId)
        return "the target belongs to somebody else now.";
    const battle = order.missionId && read(tx, BATTLES, order.missionId)?.result;
    if (battle && battle.winner !== "attacker") return "the last attack was not won.";
    return null;
}

/** Sends the fleet of one order if everything is there. Returns "sent", "paused" or null. */
function look(tx, id, { now, show }) {
    const order = read(tx, ORDERS, id);
    if (!order || order.nextAt === 0 || order.nextAt > now) return null;
    if (order.missionId && read(tx, MISSIONS, order.missionId))
        return putOff(tx, id, order, null, now + AGAIN_MS);
    const harm = danger(tx, order);
    if (harm) return stop(tx, id, order, harm, now);
    if (mayLaunchAt(order) > now) return putOff(tx, id, order, null, mayLaunchAt(order));

    const universe = universeOf(tx);
    const player = playerNow(tx, order.ownerId, now);
    const { planet } = planetNow(tx, order.from, universe, now);
    if (lacking(order, planet, player) || player.fleets >= fleetSlots(player))
        return putOff(tx, id, order, null, now + AGAIN_MS);
    const { type, units, cargo, percent } = order;
    const { missionId, mission } = sendFleet(tx, {
        ...{ planetId: order.from, player, universe, now },
        ...{ type, to: order.to, units, cargo, percent, standing: id },
    });
    raiseAlarm(tx, mission, { now, show });
    tx.db.update(ORDERS, id, {
        ...{ missionId, lastAt: now, flights: order.flights + 1 },
        ...{ nextAt: mission.arrivesAt, problem: null },
    });
    tell(tx, order.ownerId, "orders");
    return "sent";
}

export function carryOut(id, { now, show }) {
    try {
        return transaction((tx) => look(tx, id, { now, show }));
    } catch (error) {
        if (!(error instanceof Refusal)) {
            // One that fails must not be the first in line for ever.
            transaction((tx) => tx.db.update(ORDERS, id, { nextAt: now + 6 * AGAIN_MS }));
            throw error;
        }
        return transaction((tx) =>
            putOff(tx, id, read(tx, ORDERS, id), error.message, now + AGAIN_MS),
        );
    }
}

/** The ids of the orders to look at, longest waiting first. */
export async function dueOrders(now, limit) {
    const where = [
        ["nextAt", ">", 0],
        ["nextAt", "<=", now],
    ];
    const { docs } = await db.query(ORDERS, { where, orderBy: "nextAt", limit });
    return docs.map(({ id }) => id);
}

/** A player's orders for the page: with the place names, and what each waits for. */
export async function ordersOf({ id: playerId }, now) {
    const { docs } = await db.query(ORDERS, ownedBy(playerId));
    return transaction((tx) => {
        const universe = universeOf(tx);
        const player = playerNow(tx, playerId, now);
        const nameOf = (place) => {
            const planet = read(tx, PLANETS, place);
            return planet ? placeOf(planet) : showCoordinate(parseCoordinate(place));
        };
        return docs
            .sort((a, b) => a.data.givenAt - b.data.givenAt)
            .map(({ id, data: order }) => {
                const planet = planetNow(tx, order.from, universe, now)?.planet;
                const flying = Boolean(order.missionId && read(tx, MISSIONS, order.missionId));
                const again = mayLaunchAt(order);
                const waits =
                    (planet && lacking(order, planet, player)) ??
                    (player.fleets >= fleetSlots(player) ? "Waits for a free fleet slot." : null);
                return {
                    ...{ id, ...order, flying, waits, again: again > now ? again : 0 },
                    ...{ fromName: nameOf(order.from), toName: nameOf(order.to) },
                };
            });
    });
}
