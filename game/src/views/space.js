// The pages beyond one planet: fleets, galaxy, reports and ranking.
import { html, hx } from "tagline:html";
import {
    cargoSpace,
    fleetSlots,
    parseCoordinate,
    planetId,
    POSITIONS,
    showCoordinate,
    slowest,
} from "../rules/fleet.js";
import { canMove } from "../rules/fleet-state.js";
import { levelForMore, noRoom, planetLimit, survey } from "../rules/galaxy.js";
import { objectOf } from "../rules/objects.js";
import { faceTitle } from "../rules/people.js";
import { RESOURCES } from "../rules/resources.js";
import { relationOf } from "../rules/friends.js";
import { isProtected } from "../rules/protection.js";
import { randomFrom } from "../rules/random.js";
import { isHostile, MISSION_NAMES, MISSION_TYPES } from "../world/missions.js";
import { PIRATES } from "../world/store.js";
import { Flights, Planets, Toolbar } from "./chart.js";
import { PageLink } from "./layout.js";
import { LoyaltyNow, NotShaken, ToConquer } from "./loyalty.js";
import {
    Action,
    Ago,
    Badge,
    Countdown,
    duration,
    Face,
    Live,
    number,
    Panel,
    Price,
    Resource,
    Sprite,
    Units,
    Yields,
} from "./parts.js";
import { RoundPanel } from "./round.js";
import { StandingPanel } from "./standing.js";
import { Status, World } from "./status.js";

const at = (req, view, path) => req.url(`/p/${view.id}/${path}`);

// --- Fleets --------------------------------------------------------------------

const STATUS = {
    outbound: "arrives in",
    fighting: "in battle",
    holding: "on guard",
    returning: "back in",
};
const COUNTED = new Set(["outbound", "returning"]);

/** The player's fleets, and those of others on their way to the player. */
export function Fleets(req, view) {
    const { missions, player, now } = view;
    const rows = missions.map(({ id, data: mission }) => {
        const mine = mission.ownerId === player.id;
        const hostile = !mine && isHostile(mission);
        const until = mission.status === "returning" ? mission.returnsAt : mission.arrivesAt;
        return html`<li class="${hostile && "alarm"}">
            <b>${MISSION_NAMES[mission.type]}</b>
            <span>${mission.fromName} → ${mission.toName}</span>
            <span
                >${mission.battle ? STATUS.fighting : STATUS[mission.status]}
                ${COUNTED.has(mission.status) && Countdown(until, now)}</span
            >
            ${mine && mission.standing && html`<small class="quiet">standing order</small>`}
            ${mission.type === "trade" && Price(mission.cargo)}
            ${mission.status === "holding" && !mine && html`<span>of ${mission.ownerName}</span>`}
            ${(mine || mission.status === "holding") && mission.type !== "trade" && Units(mission.units)}
            ${
                mine &&
                canMove(mission, "recall", now) &&
                Action(at(req, view, "recall"), "Recall", { mission: id }, { kind: "small" })
            }
        </li>`;
    });
    return Live(
        at(req, view, "parts/fleets"),
        ["fleet"],
        Panel(
            html`Fleet movements`,
            rows.length > 0
                ? html`<ul class="missions">
                      ${rows}
                  </ul>`
                : html`<p class="quiet">No fleets in the air.</p>`,
            html` <small>${player.fleets} of ${fleetSlots(player)} slots</small>`,
        ),
    );
}

// What the name of a mission does not say.
const HINTS = {
    deploy: "ships stay",
    transport: "ships come back",
    defend: "an ally",
};

/** The player's other planets, offered where a target is typed. */
export const OwnPlanets = ({ id: here, player }) =>
    html`<datalist id="own-planets">
        ${player.planets
            .filter((id) => id !== here)
            .map((id) => html`<option value="${showCoordinate(parseCoordinate(id))}"></option>`)}
    </datalist>`;

/** How many ships the query asks for, of the `count` there are. */
const wanted = (query, id, count) =>
    Math.min(count, Math.max(0, Math.trunc(query[`ship.${id}`]) || 0));

/** The fleet form, filled in from the query. `path` and `target` are where it goes. */
function FleetForm(req, view, path, target) {
    const { planet, query } = view;
    const ships = Object.entries(planet.units).filter(([id]) => objectOf(id).kind === "ship");
    if (ships.length === 0)
        return html`<p class="quiet">There are no ships on this planet.</p>
            ${OwnPlanets(view)}`;
    return html`<form
        class="fleet"
        id="fleet-form"
        ${hx({ post: at(req, view, path), target, swap: "innerHTML" })}
    >
        <fieldset>
            <legend>Ships</legend>
            ${ships.map(
                ([id, count]) =>
                    html`<label
                        >${Sprite(req, id)} ${objectOf(id).title}
                        <small>${number(count)}</small>
                        <input
                            type="number"
                            name="ship.${id}"
                            value="${wanted(query, id, count)}"
                            min="0"
                            max="${count}"
                    /></label>`,
            )}
        </fieldset>
        <fieldset>
            <legend>Orders</legend>
            <label
                >Mission
                <select name="type">
                    ${Object.entries(MISSION_TYPES).map(
                        ([id, label]) =>
                            html`<option value="${id}" ${id === query.type && html`selected`}>
                                ${label}${HINTS[id] && ` (${HINTS[id]})`}
                            </option>`,
                    )}
                </select></label
            >
            <label
                >Target
                <input
                    name="to"
                    value="${query.to ?? ""}"
                    placeholder="1:42:8"
                    list="own-planets"
                    required
            /></label>
            ${OwnPlanets(view)}
            <label
                >Speed
                <select name="percent">
                    ${[100, 90, 80, 70, 60, 50, 40, 30, 20, 10].map(
                        (percent) => html`<option value="${percent}">${percent} %</option>`,
                    )}
                </select></label
            >
        </fieldset>
        <fieldset>
            <legend>Cargo</legend>
            ${RESOURCES.map(
                (name) =>
                    html`<label
                        >${name} <input type="number" name="cargo.${name}" value="0" min="0"
                    /></label>`,
            )}
        </fieldset>
        <div
            id="estimate"
            ${hx({
                post: at(req, view, "estimate"),
                trigger: "load, input from:#fleet-form delay:300ms",
                include: "#fleet-form",
                // Not the form's target, which it would inherit.
                target: "this",
                swap: "innerHTML",
            })}
        ></div>
        ${
            isProtected(view.player, view.now) &&
            html`<p class="quiet">
                Attacking another commander ends your protection. Pirates do not count.
            </p>`
        }
        <button class="main">Launch</button>
    </form>`;
}

export const FleetPage = (req, view) =>
    html`${view.fleets} ${Panel("Launch a fleet", FleetForm(req, view, "fleet", "#main"))}
    ${StandingPanel(req, view)}`;

/** The same form in the window over the page (Shell, views/layout.js). */
export function Launch(req, view) {
    const { planet, query } = view;
    return html`<h2>
            ${MISSION_TYPES[query.type] ?? "Launch a fleet"} ${query.to}
            <small>from ${planet.name} [${showCoordinate(planet)}]</small>
            ${Close("#modal")}
        </h2>
        <p class="problem alarm" role="alert"></p>
        ${FleetForm(req, view, "launch", "#modal")}`;
}

/** Under the form, for a mission that takes a planet: why there is no room for one. */
export const NoRoom = ({ type, player }) => {
    const problem = ["colonize", "conquer"].includes(type) && noRoom(player);
    return problem ? html`<p class="alarm">${problem}</p>` : "";
};

export const Estimate = ({ units, research, traits, fuel, flightMs }) =>
    html`<p>
        Flight ${duration(flightMs)} · fuel ${Resource("deuterium", fuel)} · speed
        ${number(slowest(units, research, traits))} · hold
        ${number(cargoSpace(units, research, traits))}
    </p>`;

// --- Galaxy --------------------------------------------------------------------

/** assets/game.js empties the element that `what` names. */
const Close = (what) =>
    html`<button type="button" class="small close" data-close="${what}" title="Close">×</button>`;

/**
 * Opens the fleet form in the window over this page; without a script, the fleet
 * page. `units` are the ships it is filled in with.
 */
function MissionLink(req, view, type, coordinate, label, units = {}) {
    const ships = Object.entries(units).map(([id, count]) => `&ship.${id}=${count}`);
    const query = `type=${type}&to=${showCoordinate(coordinate)}${ships.join("")}`;
    const window = { get: at(req, view, `parts/launch?${query}`), target: "#modal" };
    return html`<a
        href="${at(req, view, `fleet?${query}`)}"
        ${hx({ ...window, swap: "innerHTML", pushUrl: false })}
        >${label}</a
    >`;
}

/** What can be done with a place: each opens the fleet form, filled in. */
function Missions(req, view, { coordinate, planet, debris }) {
    const here = planetId(coordinate) === view.id;
    const mine = planet?.ownerId === view.player.id;
    const { player, tags, now } = view;
    const tag = tags.get(planet?.ownerId);
    const relation = planet && relationOf(player, planet.ownerId, { tag, now });
    const friend = relation === "ally";
    const other = planet && !mine && !friend && relation !== "peace" && !isProtected(planet, now);
    const treaty = planet && !mine && !friend && planet.ownerId !== PIRATES;
    const send = (type, label = type) => MissionLink(req, view, type, coordinate, label);
    return html`${!planet && send("colonize")} ${friend && send("defend")}
    ${other && html`${send("spy")} ${send("attack")}`} ${other && !planet.home && send("conquer")}
    ${mine && !here && send("deploy", "move ships here")} ${planet && !here && send("transport")}
    ${debris && send("recycle")}
    ${treaty && PageLink(at(req, view, `diplomacy?with=${planet.ownerName}`), "treaty")}`;
}

const Owner = (req, view, planet) => {
    const { ownerId, ownerName, ownerFace, protectedUntil } = planet;
    return html`${Face(req, ownerFace)}
    ${
        ownerId === PIRATES || ownerId === view.player.id
            ? ownerName
            : html`${Status(view, ownerId)}
              ${PageLink(at(req, view, `chat?with=${ownerId}`), ownerName)}`
    }
    ${ownerId === PIRATES && html`<small class="quiet">pirate</small>`}
    ${
        isProtected(planet, view.now) &&
        html`<small
            class="shield"
            title="New here: no attacks for ${duration(protectedUntil - view.now)}"
            >protected</small
        >`
    }`;
};

/**
 * What a place is like: its planet, or the one a colony ship would found there. That
 * follows from the coordinate, so it is known before.
 */
const landOf = ({ coordinate, planet }) => ({
    ...coordinate,
    ...(planet ?? survey(coordinate.position, randomFrom(planetId(coordinate)))),
});

const galaxyUrl = (req, view, kind, { galaxy, system }) =>
    at(req, view, `galaxy?view=${kind}&galaxy=${galaxy}&system=${system}`);

/** The table of one system: a page of its own, and the panel of a star on the map. */
export function Galaxy(req, view) {
    const { galaxy, system, places, player, query } = view;
    const last = view.universe.systems;
    const kind = query.view === "map" ? "map" : "table";
    const go = (to, label) => PageLink(galaxyUrl(req, view, kind, { galaxy, system: to }), label);
    const rows = places.map((place) => {
        const { coordinate, planet, debris } = place;
        const land = landOf(place);
        return html`<tr class="${planet?.ownerId === player.id && "mine"}">
            <td>${coordinate.position}</td>
            <td>${planet && Sprite(req, `planet-${planet.look}`)}</td>
            <td>${planet?.name ?? html`<span class="quiet">empty</span>`}</td>
            <td>${planet && Owner(req, view, planet)}</td>
            <td>${planet && LoyaltyNow(planet, view)}</td>
            <td>${Yields(land)}</td>
            <td>${land.fields}</td>
            <td>${debris && Price(debris)}</td>
            <td class="actions">${Missions(req, view, place)}</td>
        </tr>`;
    });
    const panel = Panel(
        html`System ${galaxy}:${system}`,
        html`${
                kind === "table" &&
                html`<p class="steps">
                    ${go(system === 1 ? last : system - 1, "◀ previous")}
                    ${go(system >= last ? 1 : system + 1, "next ▶")}
                </p>`
            }
            <table data-place="${galaxy}-${system}">
                <thead>
                    <tr>
                        <th>#</th>
                        <th></th>
                        <th>Planet</th>
                        <th>Commander</th>
                        <th title="At 0 a planet is conquered; 100 is unshaken">Loyalty</th>
                        <th title="What mines yield there; 100 % is ordinary">Yields</th>
                        <th title="Room for so many levels of buildings">Fields</th>
                        <th>Debris</th>
                        <th></th>
                    </tr>
                </thead>
                <tbody>
                    ${rows}
                </tbody>
            </table>`,
        kind === "map" && Close("#place"),
    );
    return Live(
        at(req, view, `parts/galaxy?view=${kind}&galaxy=${galaxy}&system=${system}`),
        ["map"],
        panel,
        { spreadMs: 2000 },
    );
}

/** The place that was clicked on the map. */
export function Place(req, view) {
    const { coordinate, planet, debris } = view.place;
    const id = planetId(coordinate);
    const mine = planet?.ownerId === view.player.id;
    const land = landOf(view.place);
    return Live(
        at(req, view, `parts/place?at=${id}`),
        ["map"],
        Panel(
            html`${planet?.name ?? "Empty"} <small>[${showCoordinate(coordinate)}]</small>`,
            html`<div class="place" data-place="${id}">
                ${planet && Sprite(req, `planet-${planet.look}`, 64)}
                ${planet && html`<span>${Owner(req, view, planet)}</span>`}
                ${planet && !planet.home && html`<span>loyalty ${LoyaltyNow(planet, view)} of 100</span>`}
                <span>${Yields(land)} <small class="quiet">of ordinary mines</small></span>
                <span class="quiet"
                    >${land.fields} fields · ${land.temperature - 40} to ${land.temperature}
                    °C</span
                >
                ${debris && Price(debris)}
                <span class="actions">
                    ${mine && PageLink(req.url(`/p/${id}/overview`), "open")}
                    ${Missions(req, view, view.place)}
                </span>
            </div>`,
            Close("#place"),
        ),
    );
}

const Tabs = (req, view, current) =>
    html`<nav class="tabs">
        ${Object.entries({ map: "Map", table: "Table" }).map(([kind, label]) =>
            PageLink(galaxyUrl(req, view, kind, view), label, { current: kind === current }),
        )}
    </nav>`;

/** How many planets the player holds and may hold. */
export function Room(req, view) {
    const { planets, research } = view.player;
    const limit = planetLimit(research);
    const full = planets.length >= limit;
    return Live(
        at(req, view, "parts/room"),
        ["planet"],
        html`<p class="room">
            <span class="${full ? "alarm" : "quiet"}"
                >You hold ${planets.length} of ${limit} planets</span
            >
            ${
                full &&
                html`·
                ${PageLink(at(req, view, "research"), `astrophysics ${levelForMore(research)}`)}
                needed to colonize or conquer another`
            }
        </p>`,
    );
}

// The fleets are outside World(): a live part listens to the nearest stream
// around it, and theirs is the player's.
const MapPage = (req, view) =>
    html`${Toolbar(view)}
        <div
            id="map"
            data-script="${req.asset("game/map.js")}"
            data-galaxy="${view.galaxy}"
            data-system="${view.system}"
            data-place="${at(req, view, "parts/place")}"
            data-stars="${at(req, view, "parts/galaxy")}"
        >
            <p class="loading quiet">Loading the map…</p>
            ${World(
                req,
                html`${Planets(req, view)}
                    <div id="place"></div>`,
            )}
            ${Flights(req, view)}
        </div>`;

export const GalaxyPage = (req, view) =>
    view.query.view === "table"
        ? html`${Tabs(req, view, "table")} ${Room(req, view)} ${World(req, Galaxy(req, view))}`
        : html`${Tabs(req, view, "map")} ${Room(req, view)} ${MapPage(req, view)}`;

export const everyPosition = (galaxy, system) =>
    Array.from({ length: POSITIONS }, (_, index) => ({ galaxy, system, position: index + 1 }));

// --- Reports --------------------------------------------------------------------

export function Reports(req, view) {
    const { reports, now } = view;
    const list = reports.map(
        ({ id, data }) =>
            html`<li class="${data.read ? "" : "new"}">
                ${PageLink(at(req, view, `reports/${id}`), data.title)} ${Ago(data.at, now)}
            </li>`,
    );
    return Live(
        at(req, view, "parts/reports"),
        ["reports"],
        Panel(
            "Reports",
            list.length > 0
                ? html`<ul class="reports">
                      ${list}
                  </ul>`
                : html`<p class="quiet">Nothing yet.</p>`,
        ),
    );
}

/** How many reports came since the player last saw the list, beside the menu. */
export const Unseen = (req, view) =>
    Live(
        at(req, view, "parts/unseen"),
        ["reports", "seen"],
        view.unseen > 0 && Badge(view.unseen, "new"),
    );

const Levels = (levels) => {
    const known = Object.entries(levels);
    if (known.length === 0) return html`<span class="quiet">none</span>`;
    return known.map(([id, level]) => html`<span>${objectOf(id).title} ${level}</span> `);
};

const Row = (label, value) =>
    html`<dt>${label}</dt>
        <dd>${value}</dd>`;

const Loyalty = ({ from, to, conquered, full }) =>
    html`${from} → ${to} ${conquered && "· the planet has a new commander"}
    ${full && "· not conquered: the attacker cannot hold more planets"}`;

/** The two sides, face to face. */
const Sides = (req, { attackerName, attackerFace, defenderName, defenderFace, words }) =>
    html`<div class="sides">
        ${Face(req, attackerFace, 64)} <b>${attackerName}</b>
        <span class="quiet">against</span> ${Face(req, defenderFace, 64)} <b>${defenderName}</b>
        ${words && html`<q>${words}</q>`}
    </div>`;

function BattleDetails(req, battle, details) {
    const { winner, lost, repaired, debris, loot, loyalty } = details;
    return html`${battle && Sides(req, battle)}
        <dl class="details">
            ${Row("Winner", { attacker: battle?.attackerName, defender: battle?.defenderName, draw: "nobody" }[winner] ?? winner)}
            ${
                battle?.guests?.length > 0 &&
                Row(
                    "Defended by",
                    battle.guests.map(
                        ({ name, units }) => html`<div>${name}: ${Units(units)}</div>`,
                    ),
                )
            }
            ${battle && Row("Attacker sent", Units(battle.start.attacker))}
            ${Row("Attacker lost", Units(lost.attacker))}
            ${battle && Row("Defender had", Units(battle.start.defender))}
            ${Row("Defender lost", Units(lost.defender))} ${Row("Repaired", Units(repaired))}
            ${Row("Loot", Price(loot))} ${Row("Debris", Price(debris))}
            ${loyalty && Row("Loyalty", Loyalty(loyalty))}
        </dl>
        ${
            battle?.rounds.length > 0 &&
            html`<table>
                <thead>
                    <tr>
                        <th>Round</th>
                        <th>${battle.attackerName}</th>
                        <th>${battle.defenderName}</th>
                    </tr>
                </thead>
                <tbody>
                    ${battle.rounds.map(
                        ({ round, attacker, defender }) =>
                            html`<tr>
                                <td>${round}</td>
                                ${[attacker, defender].map(
                                    (who) =>
                                        html`<td>
                                            ${number(who.hits)} shots, ${number(who.damage)}
                                            damage<br />
                                            left: ${Units(who.units)}
                                        </td>`,
                                )}
                            </tr>`,
                    )}
                </tbody>
            </table>`
        }`;
}

export function Report(req, view) {
    const { report, battle, target, player, now } = view;
    const { kind, title, at: when, details } = report;
    const known = (value, show) => (value ? show(value) : html`<span class="quiet">unknown</span>`);
    // The attacker won, and the planet is not theirs.
    const open =
        battle?.attackerId === player.id &&
        details.winner === "attacker" &&
        target &&
        !target.home &&
        target.ownerId !== player.id;
    const conquer = (label, units) =>
        MissionLink(req, view, "conquer", parseCoordinate(battle.planetId), label, units);
    const body =
        kind === "battle"
            ? BattleDetails(req, battle, details)
            : html`<dl class="details">
                  ${details.owner && Row("Commander", html`${Face(req, details.face)} ${details.owner}${details.face && `, ${faceTitle(details.face)}`}`)}
                  ${"lost" in details && Row("Probes shot down", `${number(details.lost)} of ${number(details.probes)}`)}
                  ${details.resources && Row("Resources", Price(details.resources))}
                  ${"loyalty" in details && Row("Loyalty", details.loyalty)}
                  ${details.cargo && Row("Cargo", Price(details.cargo))}
                  ${"units" in details && Row("Units", known(details.units, Units))}
                  ${"buildings" in details && Row("Buildings", known(details.buildings, Levels))}
                  ${"research" in details && Row("Research", known(details.research, Levels))}
              </dl>`;
    return Panel(
        title,
        html`<p>${Ago(when, now)}</p>
            ${
                open &&
                (details.loyalty
                    ? html`${ToConquer(target, view)}
                          <p>
                              ${conquer("Send the next fleet", battle.start.attacker)} from
                              ${view.planet.name}
                          </p>`
                    : html`${NotShaken(target, view)}
                          <p>${conquer("Conquer it")} from ${view.planet.name}</p>`)
            }
            ${body}
            <p>${PageLink(at(req, view, "reports"), "All reports")}</p>`,
    );
}

// --- Ranking --------------------------------------------------------------------

const Moved = (places) => {
    if (places === null) return html`<span class="new">new</span>`;
    if (places === 0) return html`<span class="quiet">=</span>`;
    return places > 0
        ? html`<span class="up">▲${places}</span>`
        : html`<span class="down">▼${-places}</span>`;
};

export function RankingPanel(req, view) {
    const { ranking, player, now } = view;
    if (!ranking)
        return Live(
            at(req, view, "parts/ranking"),
            ["ranking"],
            html`${RoundPanel(req, view)}
            ${Panel("Ranking", html`<p class="quiet">The first ranking is made within a minute.</p>`)}`,
            { spreadMs: 3000 },
        );
    const rows = ranking.players.map(
        (row, index) =>
            html`<tr class="${row.id === player.id && "mine"}">
                <td>${index + 1}</td>
                <td>${Moved(row.moved)}</td>
                <td>${Face(req, row.face)} ${Status(view, row.id)} ${row.name}</td>
                <td>${row.level}</td>
                <td>${number(row.total)}</td>
                <td>${number(row.economy)}</td>
                <td>${number(row.research)}</td>
                <td>${number(row.military)}</td>
                <td>${row.planets}</td>
            </tr>`,
    );
    return Live(
        at(req, view, "parts/ranking"),
        ["ranking"],
        html`${RoundPanel(req, view)}
        ${Panel(
            "Ranking",
            html`<table>
                <thead>
                    <tr>
                        <th>#</th>
                        <th></th>
                        <th>Commander</th>
                        <th>Level</th>
                        <th>Points</th>
                        <th>Economy</th>
                        <th>Research</th>
                        <th>Military</th>
                        <th>Planets</th>
                    </tr>
                </thead>
                <tbody>
                    ${rows}
                </tbody>
            </table>`,
            html` <small>${ranking.count} commanders, ${Ago(ranking.at, now)}</small>`,
        )}`,
        { spreadMs: 3000 },
    );
}

export const Ranking = (req, view) => World(req, RankingPanel(req, view));
