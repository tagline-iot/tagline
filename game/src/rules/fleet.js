// Flights: distance, speed, duration, fuel and cargo, after OGameX's
// FleetMissionService and property services (MIT; see ../../LICENSE.ogamex).
import { objectOf } from "./objects.js";
import { boost } from "./people.js";

export const GALAXIES = 3;
export const SYSTEMS = 499;
export const POSITIONS = 15;

/** The places of one system. */
export const everyPosition = (galaxy, system) =>
    Array.from({ length: POSITIONS }, (_, index) => ({ galaxy, system, position: index + 1 }));

const DRIVE_BONUS = { combustion_drive: 10, impulse_drive: 20, hyperspace_drive: 30 };

/** A coordinate as text, "1:42:8", and the id of the planet there, "1-42-8". */
export const showCoordinate = ({ galaxy, system, position }) => `${galaxy}:${system}:${position}`;
export const planetId = ({ galaxy, system, position }) => `${galaxy}-${system}-${position}`;

const inRange = (value, max) => Number.isInteger(value) && value >= 1 && value <= max;

/** `{galaxy, system, position}` from "1-42-8" or "1:42:8"; null if it is not one. */
export function parseCoordinate(text) {
    const match = /^(\d{1,3})[-:](\d{1,3})[-:](\d{1,2})$/.exec(String(text));
    if (!match) return null;
    const [galaxy, system, position] = match.slice(1).map(Number);
    if (!inRange(galaxy, GALAXIES) || !inRange(system, SYSTEMS) || !inRange(position, POSITIONS))
        return null;
    return { galaxy, system, position };
}

// Galaxies and systems are rings: the last one is next to the first.
const ring = (a, b, size) => Math.min(Math.abs(a - b), size - Math.abs(a - b));

export function distance(from, to) {
    if (from.galaxy !== to.galaxy) return 20_000 * ring(from.galaxy, to.galaxy, GALAXIES);
    if (from.system !== to.system) return 2_700 + 95 * ring(from.system, to.system, SYSTEMS);
    if (from.position !== to.position) return 1_000 + 5 * Math.abs(from.position - to.position);
    return 5;
}

/** A ship's speed with the owner's research and traits: the best engine it can use, and its bonus. */
export function shipSpeed(id, research = {}, traits) {
    const ship = objectOf(id);
    let speed = ship.speed;
    let drive = Object.keys(ship.requires)
        .filter((need) => need in DRIVE_BONUS)
        .at(-1);
    for (const engine of ship.engines ?? []) {
        if ((research[engine.drive] ?? 0) >= engine.level) {
            speed = engine.speed;
            drive = engine.drive;
        }
    }
    const bonus = drive ? DRIVE_BONUS[drive] * (research[drive] ?? 0) : 0;
    return Math.trunc(boost(speed + Math.trunc((speed * bonus) / 100), traits, "speed"));
}

const ships = (units) => Object.entries(units).filter(([, count]) => count > 0);

export const slowest = (units, research, traits) =>
    Math.min(...ships(units).map(([id]) => shipSpeed(id, research, traits)));

/** How long a flight takes, in ms. `percent` is the engines' throttle, 10 to 100. */
export function flightTime(
    from,
    to,
    units,
    research,
    percent = 100,
    { fleetSpeed = 1 } = {},
    traits,
) {
    const way = Math.sqrt((distance(from, to) * 10) / slowest(units, research, traits));
    const seconds = Math.round(((35_000 / (percent / 10)) * way + 10) / fleetSpeed);
    return Math.max(1, seconds) * 1000;
}

/** The deuterium a flight burns, there and back. The universe's speed does not change it. */
export function fuelFor(from, to, units, research, percent = 100, traits) {
    const way = distance(from, to);
    const seconds = flightTime(from, to, units, research, percent, {}, traits) / 1000;
    let fuel = 0;
    for (const [id, count] of ships(units)) {
        const pace =
            (35_000 / Math.max(0.5, seconds - 10)) *
            Math.sqrt((way * 10) / shipSpeed(id, research, traits));
        fuel += Math.max(1, ((objectOf(id).fuel * count * way) / 35_000) * (pace / 10 + 1) ** 2);
    }
    return Math.max(1, Math.round(fuel));
}

/** How many fleets a commander can have in the air. */
export const fleetSlots = (player) => 1 + (player.research.computer_technology ?? 0);

export function capacityOf(id, research = {}, traits) {
    const base = objectOf(id).capacity;
    const known = base + Math.trunc((base * 5 * (research.hyperspace_technology ?? 0)) / 100);
    return Math.trunc(boost(known, traits, "hold"));
}

export const cargoSpace = (units, research, traits) =>
    ships(units).reduce((sum, [id, count]) => sum + capacityOf(id, research, traits) * count, 0);
