// The pages about one planet: overview, buildings, research, shipyard, defense.
import { html, hx } from "tagline:html";
import { buildingTime, costOf, missing, researchTime, unitTime } from "../rules/build.js";
import { energyOf, production, storage } from "../rules/economy.js";
import { shotDown } from "../rules/espionage.js";
import { showCoordinate } from "../rules/fleet.js";
import { loyaltyAt, recovery } from "../rules/loyalty.js";
import { BUILDINGS, DEFENSES, objectOf, RESEARCH, SHIPS } from "../rules/objects.js";
import { boost } from "../rules/people.js";
import { usedFields, yardFinish } from "../rules/planet.js";
import { RESOURCES } from "../rules/resources.js";
import { GATE, gateProblem, phaseOf } from "../rules/rounds.js";
import { Identity } from "./commander.js";
import {
    Action,
    Countdown,
    duration,
    Live,
    number,
    Panel,
    Price,
    Progress,
    Sprite,
    Yields,
} from "./parts.js";

const at = (req, view, path) => req.url(`/p/${view.id}/${path}`);

/** The stores and energy of the planet, counted on in the browser. */
export function Hud(req, view) {
    const { planet, player, universe } = view;
    const { perHour, energy, factor } = production(
        planet,
        player.research,
        universe,
        player.traits,
    );
    const limits = storage(planet);
    const waiting = phaseOf(view.round, view.now) === "early";
    return Live(
        at(req, view, "parts/hud"),
        ["planet"],
        html`<dl class="hud">
            ${RESOURCES.map((name) => {
                const rate = waiting ? 0 : perHour[name];
                // A full store takes no more; game.js marks it when it fills.
                const full = rate > 0 && planet.resources[name] >= limits[name];
                return html`<div
                    class="${name} ${full && "full"}"
                    title="Stores hold ${number(limits[name])}"
                >
                    <dt>${name}</dt>
                    <dd
                        data-store="${name}"
                        data-amount="${planet.resources[name].toFixed(2)}"
                        data-rate="${rate}"
                        data-limit="${limits[name]}"
                    >
                        ${number(planet.resources[name])}
                    </dd>
                    <dd class="rate">
                        <span>${rate > 0 && "+"}${number(rate)} an hour</span>
                        <span>stores full</span>
                    </dd>
                </div>`;
            })}
            <div
                class="energy ${factor < 1 && "short"}"
                title="Mines run at ${Math.round(factor * 100)} %"
            >
                <dt>energy</dt>
                <dd>${number(energy.produced - energy.used)}</dd>
                <dd class="rate">${number(energy.produced)} made, ${number(energy.used)} used</dd>
            </div>
        </dl>`,
    );
}

export function Queues(req, view) {
    const { planet, player, now } = view;
    const { researching } = player;
    const building = planet.queue.map(
        (item) =>
            html`<li>
                <span>${objectOf(item.building).title} ${item.level}</span>
                ${
                    item.finishesAt
                        ? Countdown(item.finishesAt, now)
                        : html`<span class="quiet">waiting</span>`
                }
                ${Action(at(req, view, "cancel"), "×", { item: item.id }, { kind: "small" })}
                ${item.finishesAt && Progress(item.startedAt, item.finishesAt, now)}
            </li>`,
    );
    const yard = planet.yard.map(
        (order) =>
            html`<li>
                <span
                    >${objectOf(order.unit).title} × ${number(order.count - order.delivered)}</span
                >
                ${
                    order.startedAt
                        ? html`${Countdown(yardFinish(order), now)}
                          ${Progress(order.startedAt, yardFinish(order), now)}`
                        : html`<span class="quiet">waiting</span>`
                }
            </li>`,
    );
    const research =
        researching &&
        html`<li>
            <span>${objectOf(researching.tech).title} ${researching.level}</span>
            ${Countdown(researching.finishesAt, now)}
            ${Progress(researching.startedAt, researching.finishesAt, now)}
        </li>`;
    const idle = html`<p class="quiet">Idle.</p>`;
    return Live(
        at(req, view, "parts/queues"),
        ["planet"],
        html`<div class="columns">
            ${Panel(
                "Construction",
                building.length
                    ? html`<ul class="queue">
                          ${building}
                      </ul>`
                    : idle,
            )}
            ${Panel(
                "Shipyard",
                yard.length
                    ? html`<ul class="queue">
                          ${yard}
                      </ul>`
                    : idle,
            )}
            ${Panel(
                "Laboratory",
                research
                    ? html`<ul class="queue">
                          ${research}
                      </ul>`
                    : idle,
            )}
        </div>`,
    );
}

export function Overview(req, view) {
    return html`<div class="pair">${Identity(req, view)} ${PlanetPanel(req, view)}</div>
        ${Queues(req, view)} ${view.fleets}`;
}

function PlanetPanel(req, view) {
    const { planet, universe, now } = view;
    return Panel(
        html`${planet.name} <small>[${showCoordinate(planet)}]</small>`,
        html`<div class="planet">
            ${Sprite(req, `planet-${planet.look}`, 128, planet.name)}
            <dl>
                <dt>Fields</dt>
                <dd>${usedFields(planet)} of ${planet.fields}</dd>
                <dt>Temperature</dt>
                <dd>${planet.temperature - 40} to ${planet.temperature} °C</dd>
                <dt>Yields</dt>
                <dd>${Yields(planet)}</dd>
                <dt>Ships and defenses</dt>
                <dd>${number(Object.values(planet.units).reduce((sum, n) => sum + n, 0))}</dd>
                <dt>Against spies</dt>
                <dd
                    title="From a spy of your own espionage level; each level you are ahead doubles it"
                >
                    shoots down ${Math.floor(shotDown(planet.units) * 100)}% of probes
                </dd>
                <dt>Loyalty</dt>
                <dd title="${!planet.home && `Regains ${number(recovery(universe))} an hour`}">
                    ${
                        planet.home
                            ? "homeworld, cannot be conquered"
                            : `${Math.floor(loyaltyAt(planet, universe, now))} of 100`
                    }
                </dd>
                <dt>Rank</dt>
                <dd>${view.rank ?? "not ranked yet"}</dd>
            </dl>
            <form ${hx({ post: at(req, view, "rename"), target: "#main" })}>
                <label>Name <input name="name" value="${planet.name}" maxlength="24" /></label>
                <button>Rename</button>
            </form>
        </div>`,
        planet.battle && html` <b class="alarm">under attack</b>`,
    );
}

const Needs = (needs) =>
    html`<p class="needs">
        Needs
        ${needs.map(({ id, level, have }) => html`<span>${objectOf(id).title} ${level} (${have})</span> `)}
    </p>`;

const Card = (req, id, { level, body, held }) =>
    html`<article class="card" id="card-${id}">
        ${Sprite(req, id, 64)}
        <h3>${objectOf(id).title} <small>${held ?? `level ${level}`}</small></h3>
        ${body}
    </article>`;

export function Buildings(req, view) {
    const { planet, player, universe } = view;
    const cards = BUILDINGS.map((id) => {
        const level = planet.buildings[id] ?? 0;
        const queued = planet.queue.filter(({ building }) => building === id).length;
        const next = level + queued + 1;
        const needs = missing(id, planet.buildings, player.research);
        if (needs.length > 0) return Card(req, id, { level, body: Needs(needs) });
        const no = id === GATE && gateProblem(planet, next, universe);
        if (no) return Card(req, id, { level, body: html`<p class="quiet">${no}</p>` });
        const cost = costOf(id, next);
        const change =
            energyOf(id, next, player.research) - energyOf(id, next - 1, player.research);
        const energy = change > 0 ? boost(change, player.traits, "energy") : change;
        // A building may wait in the queue until it can be paid for.
        const pay = planet.queue.length === 0 && { cost, have: planet.resources };
        return Card(req, id, {
            level,
            body: html`${Price(cost, planet.resources)}
                <p class="quiet">
                    ${duration(buildingTime(id, next, planet.buildings, universe, player.traits))}
                    ${energy !== 0 && html`· ${energy > 0 && "+"}${number(energy)} energy`}
                </p>
                ${Action(at(req, view, "build"), `Build ${next}`, { building: id }, pay || {})}`,
        });
    });
    // No form fields here, so the whole list may be replaced when a building is done.
    return Live(
        at(req, view, "parts/buildings"),
        ["planet"],
        html`${Queues(req, view)}
            <div class="cards">${cards}</div>`,
    );
}

export function Research(req, view) {
    const { planet, player, universe } = view;
    const lab = planet.buildings.research_lab ?? 0;
    const cards = RESEARCH.map((id) => {
        const level = player.research[id] ?? 0;
        const needs = missing(id, planet.buildings, player.research);
        if (needs.length > 0) return Card(req, id, { level, body: Needs(needs) });
        const cost = costOf(id, level + 1);
        return Card(req, id, {
            level,
            body: html`${Price(cost, planet.resources)}
                <p class="quiet">
                    ${duration(researchTime(id, level + 1, lab, universe, player.traits))}
                </p>
                ${Action(
                    at(req, view, "research"),
                    `Research ${level + 1}`,
                    { tech: id },
                    { disabled: Boolean(player.researching), cost, have: planet.resources },
                )}`,
        });
    });
    return Live(
        at(req, view, "parts/research"),
        ["planet"],
        html`${Queues(req, view)}
            <div class="cards">${cards}</div>`,
    );
}

/** Ships or defenses. Holds number fields, so only the queues are live. */
function Yard(req, view, units, back) {
    const { planet, player, universe } = view;
    const cards = units.map((id) => {
        const held = `${number(planet.units[id] ?? 0)} here`;
        const needs = missing(id, planet.buildings, player.research);
        if (needs.length > 0) return Card(req, id, { held, body: Needs(needs) });
        const { attack, shield, structure } = objectOf(id);
        return Card(req, id, {
            held,
            body: html`${Price(costOf(id), planet.resources)}
                <p class="quiet">
                    ${duration(unitTime(id, planet.buildings, universe, player.traits))} · attack
                    ${number(attack)} · shield ${number(shield)} · hull ${number(structure / 10)}
                </p>
                <form ${hx({ post: at(req, view, "yard"), target: "#main" })}>
                    <input type="hidden" name="unit" value="${id}" />
                    <input type="hidden" name="page" value="${back}" />
                    <input
                        type="number"
                        name="count"
                        value="1"
                        min="1"
                        max="10000"
                        aria-label="How many"
                    />
                    <button>Order</button>
                </form>`,
        });
    });
    return html`${Queues(req, view)}
        <div class="cards">${cards}</div>`;
}

export const Shipyard = (req, view) => Yard(req, view, SHIPS, "shipyard");
export const Defense = (req, view) => Yard(req, view, DEFENSES, "defense");
