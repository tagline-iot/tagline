// The pages beyond one planet: fleets, galaxy, reports and ranking.
import { html, hx } from "tagline:html";
import { cargoSpace, POSITIONS, showCoordinate, slowest, SYSTEMS } from "../rules/fleet.js";
import { objectOf } from "../rules/objects.js";
import { RESOURCES } from "../rules/resources.js";
import { fleetSlots, MISSION_TYPES } from "../world/missions.js";
import { PIRATES } from "../world/store.js";
import { PageLink } from "./layout.js";
import {
    Action,
    Ago,
    Countdown,
    duration,
    Live,
    number,
    Panel,
    Price,
    Resource,
    Sprite,
    Units,
} from "./parts.js";
import { Status, World } from "./status.js";

const at = (req, view, path) => req.url(`/p/${view.id}/${path}`);

// --- Fleets --------------------------------------------------------------------

const STATUS = { outbound: "arrives in", fighting: "in battle", returning: "back in" };

/** The player's fleets, and those of others on their way to the player. */
export function Fleets(req, view) {
    const { missions, player, now } = view;
    const rows = missions.map(({ id, data: mission }) => {
        const mine = mission.ownerId === player.id;
        const hostile = !mine && mission.type !== "transport";
        const until = mission.status === "returning" ? mission.returnsAt : mission.arrivesAt;
        return html`<li class="${hostile && "alarm"}">
            <b>${MISSION_TYPES[mission.type]}</b>
            <span>${mission.fromName} → ${mission.toName}</span>
            <span
                >${STATUS[mission.status]}
                ${mission.status !== "fighting" && Countdown(until, now)}</span
            >
            ${mine && Units(mission.units)}
            ${
                mine &&
                mission.status === "outbound" &&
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

export function FleetPage(req, view) {
    const { planet, query } = view;
    const ships = Object.entries(planet.units).filter(([id]) => objectOf(id).kind === "ship");
    const form = html`<form
        class="fleet"
        id="fleet-form"
        ${hx({ post: at(req, view, "fleet"), target: "#main" })}
    >
        <fieldset>
            <legend>Ships</legend>
            ${ships.map(
                ([id, count]) =>
                    html`<label
                        >${Sprite(req, id)} ${objectOf(id).title}
                        <small>${number(count)}</small>
                        <input type="number" name="ship.${id}" value="0" min="0" max="${count}"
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
                                ${label}
                            </option>`,
                    )}
                </select></label
            >
            <label
                >Target <input name="to" value="${query.to ?? ""}" placeholder="1:42:8" required
            /></label>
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
        <button class="main">Launch</button>
    </form>`;
    return html`${view.fleets}
    ${Panel(
        "Launch a fleet",
        ships.length > 0 ? form : html`<p class="quiet">There are no ships on this planet.</p>`,
    )}`;
}

export const Estimate = ({ units, research, fuel, flightMs }) =>
    html`<p>
        Flight ${duration(flightMs)} · fuel ${Resource("deuterium", fuel)} · speed
        ${number(slowest(units, research))} · hold ${number(cargoSpace(units, research))}
    </p>`;

// --- Galaxy --------------------------------------------------------------------

export function Galaxy(req, view) {
    const { galaxy, system, places, player } = view;
    const go = (to, label) =>
        PageLink(at(req, view, `galaxy?galaxy=${galaxy}&system=${to}`), label);
    const send = (type, to, label) =>
        PageLink(at(req, view, `fleet?type=${type}&to=${showCoordinate(to)}`), label);
    const rows = places.map(({ coordinate, planet, debris }) => {
        const mine = planet?.ownerId === player.id;
        return html`<tr class="${mine && "mine"}">
            <td>${coordinate.position}</td>
            <td>${planet && Sprite(req, `planet-${planet.look}`)}</td>
            <td>${planet?.name ?? html`<span class="quiet">empty</span>`}</td>
            <td>
                ${
                    planet &&
                    (planet.ownerId === PIRATES || mine
                        ? planet.ownerName
                        : html`${Status(view, planet.ownerId)}
                          ${PageLink(at(req, view, `chat?with=${planet.ownerId}`), planet.ownerName)}`)
                }
            </td>
            <td>${debris && Price(debris)}</td>
            <td class="actions">
                ${!planet && send("colonize", coordinate, "colonize")}
                ${planet && !mine && html`${send("spy", coordinate, "spy")} ${send("attack", coordinate, "attack")}`}
                ${planet && !mine && !planet.home && send("conquer", coordinate, "conquer")}
                ${planet && send("transport", coordinate, "transport")}
                ${debris && send("recycle", coordinate, "recycle")}
            </td>
        </tr>`;
    });
    const panel = Panel(
        html`System ${galaxy}:${system}`,
        html`<p class="steps">
                ${go(system === 1 ? SYSTEMS : system - 1, "◀ previous")}
                ${go(system === SYSTEMS ? 1 : system + 1, "next ▶")}
            </p>
            <table>
                <thead>
                    <tr>
                        <th>#</th>
                        <th></th>
                        <th>Planet</th>
                        <th>Commander</th>
                        <th>Debris</th>
                        <th></th>
                    </tr>
                </thead>
                <tbody>
                    ${rows}
                </tbody>
            </table>`,
    );
    // Loaded again only after a gap in the stream: the marks may be old then.
    return Live(at(req, view, `parts/galaxy?galaxy=${galaxy}&system=${system}`), [], panel);
}

export const GalaxyPage = (req, view) => World(req, Galaxy(req, view));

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

function BattleDetails(battle, details) {
    const { winner, lost, repaired, debris, loot, loyalty } = details;
    return html`<dl class="details">
            ${Row("Winner", { attacker: battle?.attackerName, defender: battle?.defenderName, draw: "nobody" }[winner] ?? winner)}
            ${Row("Attacker lost", Units(lost.attacker))}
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
    const { report, battle, now } = view;
    const { kind, title, at: when, details } = report;
    const known = (value, show) => (value ? show(value) : html`<span class="quiet">unknown</span>`);
    const body =
        kind === "battle"
            ? BattleDetails(battle, details)
            : html`<dl class="details">
                  ${details.owner && Row("Commander", details.owner)}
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
            Panel("Ranking", html`<p class="quiet">The first ranking is made within a minute.</p>`),
            { spreadMs: 3000 },
        );
    const rows = ranking.players.map(
        (row, index) =>
            html`<tr class="${row.id === player.id && "mine"}">
                <td>${index + 1}</td>
                <td>${Moved(row.moved)}</td>
                <td>${Status(view, row.id)} ${row.name}</td>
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
        Panel(
            "Ranking",
            html`<table>
                <thead>
                    <tr>
                        <th>#</th>
                        <th></th>
                        <th>Commander</th>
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
        ),
        { spreadMs: 3000 },
    );
}

export const Ranking = (req, view) => World(req, RankingPanel(req, view));
