// A planet through time. advance() takes a planet as it was stored and
// returns it as it is `now`: resources produced, finished buildings raised,
// finished units delivered, and the next building in the queue started.
//
// It is pure and can run at any time, by anyone, any number of times: a page
// shows the result without saving it, and an order, a workflow step or the
// repair job saves it. That is what makes late and repeated workflow steps
// harmless.
//
//   planet = { galaxy, system, position, fields, temperature, buildings,
//              units, resources, updatedAt, queue, yard, ... }
//   queue  = [{ id, building, level, startedAt, finishesAt }]  the first one is
//            being built and paid for; the others wait, with null times
//   yard   = [{ id, unit, count, delivered, unitMs, startedAt }]  paid when ordered
import { buildingTime, costOf } from "./build.js";
import { accrue, production } from "./economy.js";
import { covers, subtract } from "./resources.js";

export const QUEUE_LIMIT = 5;

export const usedFields = (planet) =>
    Object.values(planet.buildings).reduce((sum, level) => sum + level, 0);

export const yardFinish = (order) => order.startedAt + order.count * order.unitMs;

function produceUntil(planet, research, universe, at, traits) {
    if (at <= planet.updatedAt) return planet;
    const { perHour } = production(planet, research, universe, traits);
    return { ...planet, resources: accrue(planet, perHour, at - planet.updatedAt), updatedAt: at };
}

/**
 * Starts the first building of the queue at `at`, paying for it. Buildings
 * the planet cannot pay for leave the queue and are added to `events`.
 */
export function startNext(planet, universe, at, events = [], traits = undefined) {
    const queue = [...planet.queue];
    while (queue.length > 0 && queue[0].finishesAt === null) {
        const { building, level } = queue[0];
        const cost = costOf(building, level);
        if (covers(planet.resources, cost)) {
            const time = buildingTime(building, level, planet.buildings, universe, traits);
            queue[0] = { ...queue[0], startedAt: at, finishesAt: at + time };
            return { ...planet, resources: subtract(planet.resources, cost), queue };
        }
        events.push({ kind: "unaffordable", building, level, at });
        // The later levels of the same building cannot be built either.
        const kept = queue.filter((item) => item.building !== building);
        queue.splice(0, queue.length, ...kept);
    }
    return { ...planet, queue };
}

function deliver(planet, now, events) {
    const units = { ...planet.units };
    const yard = [...planet.yard];
    while (yard.length > 0) {
        const order = yard[0];
        const ready = Math.min(
            order.count,
            Math.max(0, Math.floor((now - order.startedAt) / order.unitMs)),
        );
        if (ready > order.delivered)
            units[order.unit] = (units[order.unit] ?? 0) + ready - order.delivered;
        if (ready < order.count) {
            yard[0] = { ...order, delivered: ready };
            break;
        }
        yard.shift();
        const at = yardFinish(order);
        events.push({ kind: "units", unit: order.unit, count: order.count, at });
        if (yard.length > 0) yard[0] = { ...yard[0], startedAt: at };
    }
    return { ...planet, units, yard };
}

/** `{ planet, events }`: the planet `now`, and what finished since it was stored. */
export function advance(stored, research, universe, now, traits) {
    const events = [];
    let planet = stored;
    while (planet.queue.length > 0 && planet.queue[0].finishesAt <= now) {
        const { building, level, finishesAt } = planet.queue[0];
        planet = produceUntil(planet, research, universe, finishesAt, traits);
        planet = {
            ...planet,
            buildings: { ...planet.buildings, [building]: level },
            queue: planet.queue.slice(1),
        };
        events.push({ kind: "building", building, level, at: finishesAt });
        planet = startNext(planet, universe, finishesAt, events, traits);
    }
    planet = produceUntil(planet, research, universe, now, traits);
    planet = deliver(planet, now, events);
    return { planet, events };
}

/** When the planet next needs a workflow step; 0 for never (a number, so it can be indexed). */
export function dueAt({ queue, yard }) {
    const times = [];
    if (queue.length > 0) times.push(queue[0].finishesAt);
    if (yard.length > 0) times.push(yardFinish(yard[0]));
    return times.length > 0 ? Math.min(...times) : 0;
}
