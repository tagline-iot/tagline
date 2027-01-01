// Planets in the database: loading them as they are now, and the orders a
// player gives on one.
import { randomUUID } from "tagline:crypto";
import { start } from "tagline:workflow";
import { costOf, missing, unitTime } from "../rules/build.js";
import { showCoordinate } from "../rules/fleet.js";
import { objectOf } from "../rules/objects.js";
import { CAPTAINS } from "../rules/people.js";
import { advance, dueAt, QUEUE_LIMIT, startNext, usedFields, yardFinish } from "../rules/planet.js";
import { add, covers, scale, subtract, total } from "../rules/resources.js";
import { GATE, gateProblem } from "../rules/rounds.js";
import { learn } from "./experience.js";
import { playerNow } from "./players.js";
import { tell } from "./live.js";
import { chart } from "./map.js";
import { report } from "./reports.js";
import { noteGate } from "./rounds.js";
import { PLANETS, read, refuse } from "./store.js";

// Units one planet may hold with those on order: a battle fits its limits.
export const MAX_UNITS = 10_000;

/** The traits that count on a planet: a pirate captain's, or its owner's. */
export const traitsAt = (planet, owner) =>
    planet.captain ? CAPTAINS[planet.captain].traits : (owner?.traits ?? {});

/** The planet as it is `now`, not saved: `{ planet, events }`, or null if there is none. */
export function planetNow(tx, id, universe, now) {
    const stored = read(tx, PLANETS, id);
    if (!stored) return null;
    const owner = playerNow(tx, stored.ownerId, now);
    return advance(stored, owner?.research ?? {}, universe, now, traitsAt(stored, owner));
}

/** Saves the planet, reports what `events` finished on it and updates open pages. */
export function savePlanet(tx, id, planet, events = []) {
    const { ownerId, name } = planet;
    for (const { kind, building, level, at } of events)
        if (kind === "building") learn(tx, ownerId, total(costOf(building, level)), at);
    tx.db.set(PLANETS, id, { ...planet, dueAt: dueAt(planet) });
    for (const event of events) {
        if (event.kind === "building" && event.building === GATE)
            noteGate(tx, id, planet, event.at);
        if (event.kind !== "unaffordable") continue;
        const { title } = objectOf(event.building);
        report(tx, `${id}-${event.building}-${event.level}-${event.at}`, ownerId, {
            kind: "queue",
            title: `${name}: ${title} level ${event.level} was not started for lack of resources`,
            at: event.at,
            planetId: id,
        });
    }
    tell(tx, ownerId, "planet");
}

/** The player's own planet now, or a refusal. */
export function ownPlanet(tx, id, playerId, universe, now) {
    const current = planetNow(tx, id, universe, now);
    if (current?.planet.ownerId !== playerId) refuse("This is not one of your planets.");
    return current;
}

// One run of game-queue follows each queue. The planet names the run it
// belongs to; a run that is no longer named ends at its next step, so
// starting a new one replaces it.
function follow(planet, id, queue, until) {
    const run = randomUUID();
    start("game-queue", { queue, id, until }, { runId: run });
    return { ...planet, runs: { ...planet.runs, [queue]: run } };
}

const levelAfterQueue = (planet, building) =>
    (planet.buildings[building] ?? 0) +
    planet.queue.filter((item) => item.building === building).length;

/** Adds the next level of a building to the queue. */
export function orderBuilding(tx, { planetId, player, building, universe, now }) {
    if (objectOf(building)?.kind !== "building") refuse("There is no such building.");
    const current = ownPlanet(tx, planetId, player.id, universe, now);
    let { planet } = current;
    if (planet.queue.length >= QUEUE_LIMIT)
        refuse(`The queue holds at most ${QUEUE_LIMIT} buildings.`);
    if (usedFields(planet) + planet.queue.length >= planet.fields)
        refuse("Every field of the planet is built on.");
    if (missing(building, planet.buildings, player.research).length > 0)
        refuse(`${objectOf(building).title} is not available yet.`);
    const level = levelAfterQueue(planet, building) + 1;
    const no = building === GATE && gateProblem(planet, level, universe);
    if (no) refuse(no);
    const idle = planet.queue.length === 0;
    if (idle && !covers(planet.resources, costOf(building, level)))
        refuse(`Not enough resources for ${objectOf(building).title} level ${level}.`);
    const item = { id: randomUUID(), building, level, startedAt: null, finishesAt: null };
    planet = { ...planet, queue: [...planet.queue, item] };
    if (idle) {
        planet = startNext(planet, universe, now, [], player.traits);
        planet = follow(planet, planetId, "build", planet.queue[0].finishesAt);
    }
    savePlanet(tx, planetId, planet, current.events);
}

/** Takes a building out of the queue; one under construction gives its cost back. */
export function cancelBuilding(tx, { planetId, player, itemId, universe, now }) {
    const current = ownPlanet(tx, planetId, player.id, universe, now);
    let { planet } = current;
    const at = planet.queue.findIndex(({ id }) => id === itemId);
    if (at < 0) refuse("That building is no longer in the queue.");
    const item = planet.queue[at];
    // Later levels of the same building rest on this one.
    const queue = planet.queue.filter(
        (other, index) => index !== at && !(index > at && other.building === item.building),
    );
    planet = { ...planet, queue };
    if (item.finishesAt !== null) {
        const refund = add(planet.resources, costOf(item.building, item.level));
        planet = startNext(
            { ...planet, resources: refund },
            universe,
            now,
            current.events,
            player.traits,
        );
        if (planet.queue.length > 0)
            planet = follow(planet, planetId, "build", planet.queue[0].finishesAt);
    }
    savePlanet(tx, planetId, planet, current.events);
}

/** Orders ships or defenses; they are paid for at once and delivered one by one. */
export function orderUnits(tx, { planetId, player, unit, count, universe, now }) {
    const object = objectOf(unit);
    if (object?.kind !== "ship" && object?.kind !== "defense") refuse("There is no such unit.");
    if (!Number.isSafeInteger(count) || count < 1) refuse("Order at least one.");
    const current = ownPlanet(tx, planetId, player.id, universe, now);
    let { planet } = current;
    if (planet.yard.length >= QUEUE_LIMIT) refuse(`The shipyard takes ${QUEUE_LIMIT} orders.`);
    if (!(planet.buildings.shipyard > 0)) refuse("Build a shipyard first.");
    if (missing(unit, planet.buildings, player.research).length > 0)
        refuse(`${object.title} is not available yet.`);
    const held = Object.values(planet.units).reduce((sum, n) => sum + n, 0);
    const ordered = planet.yard.reduce((sum, order) => sum + order.count - order.delivered, 0);
    if (held + ordered + count > MAX_UNITS)
        refuse(`A planet holds at most ${MAX_UNITS} ships and defenses.`);
    const cost = scale(costOf(unit), count);
    if (!covers(planet.resources, cost))
        refuse(`Not enough resources for ${count} ${object.title}.`);
    const idle = planet.yard.length === 0;
    const order = {
        id: randomUUID(),
        unit,
        count,
        delivered: 0,
        unitMs: unitTime(unit, planet.buildings, universe, player.traits),
        startedAt: idle ? now : null,
    };
    planet = {
        ...planet,
        resources: subtract(planet.resources, cost),
        yard: [...planet.yard, order],
    };
    if (idle) planet = follow(planet, planetId, "yard", yardFinish(order));
    savePlanet(tx, planetId, planet, current.events);
}

export function renamePlanet(tx, { planetId, player, name, universe, now }) {
    const title = String(name ?? "").trim();
    if (!/^[\p{L}\p{N}][\p{L}\p{N} _.-]{1,23}$/u.test(title))
        refuse("A name has 2 to 24 letters, digits, spaces, dots or dashes.");
    const current = ownPlanet(tx, planetId, player.id, universe, now);
    const planet = { ...current.planet, name: title };
    savePlanet(tx, planetId, planet, current.events);
    chart(tx, planetId, planet);
}

/** What a queue needs next: when its first item is done, or null when it is empty. */
export function queueDeadline(planet, queue) {
    if (queue === "build") return planet.queue[0]?.finishesAt ?? null;
    return planet.yard.length > 0 ? yardFinish(planet.yard[0]) : null;
}

/**
 * A step of the game-queue workflow: brings the planet up to date and
 * returns the queue's next deadline, or null when the run has nothing left
 * to do.
 */
export function followPlanet(tx, { queue, id, run, universe, now }) {
    const current = planetNow(tx, id, universe, now);
    if (!current || current.planet.runs?.[queue] !== run) return null;
    savePlanet(tx, id, current.planet, current.events);
    return queueDeadline(current.planet, queue);
}

/** Starts new runs for queues whose deadline has passed unnoticed. */
export function repairPlanet(tx, { id, universe, now }) {
    const current = planetNow(tx, id, universe, now);
    if (!current) return;
    let { planet } = current;
    for (const queue of ["build", "yard"]) {
        const until = queueDeadline(planet, queue);
        if (until !== null) planet = follow(planet, id, queue, until);
    }
    savePlanet(tx, id, planet, current.events);
}

export const placeOf = (planet) => `${planet.name} [${showCoordinate(planet)}]`;
