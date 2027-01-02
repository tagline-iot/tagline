// Standing orders on the fleet page: the list, and the form for a new one.
import { html, hx } from "tagline:html";
import { fleetSlots, parseCoordinate, showCoordinate } from "../rules/fleet.js";
import { objectOf } from "../rules/objects.js";
import { isProtected } from "../rules/protection.js";
import { RESOURCES, total } from "../rules/resources.js";
import { LONGEST_PAUSE, MOST_ORDERS, REPEATED, SENT } from "../rules/standing.js";
import { MISSION_TYPES } from "../world/missions.js";
import { Action, Countdown, Live, number, Panel, Price, Sprite, Units } from "./parts.js";

const at = (req, view, path) => req.url(`/p/${view.id}/${path}`);

function State(order, now) {
    const { nextAt, problem, flying, waits, again } = order;
    if (nextAt === 0) return html`<span class="alarm">Paused${problem && html`: ${problem}`}</span>`;
    if (flying) return html`<span>Its fleet is in the air.</span>`;
    if (again) return html`<span>Next in ${Countdown(again, now)}</span>`;
    return html`<span class="quiet">${waits ?? problem ?? "Sets out in a moment."}</span>`;
}

export function Orders(req, view) {
    const { orders, now } = view;
    const button = (id, what, label, more) =>
        Action(at(req, view, "standing"), label, { id, what }, { kind: "small", ...more });
    const rows = orders.map(
        (order) =>
            html`<li>
                <b>${MISSION_TYPES[order.type]}</b>
                <span>${order.fromName} → ${order.toName}</span>
                ${Units(order.units)} ${total(order.cargo) > 0 && Price(order.cargo)}
                ${total(order.keep) > 0 && html`<span>leaves ${Price(order.keep)}</span>`}
                ${order.every > 0 && html`<span>every ${number(order.every)} min at most</span>`}
                <span class="quiet">${number(order.flights)} sent</span>
                ${State(order, now)}
                ${order.nextAt === 0 ? button(order.id, "resume", "Resume") : button(order.id, "pause", "Pause")}
                ${button(order.id, "delete", "Delete", { confirm: "Delete this standing order?" })}
            </li>`,
    );
    return Live(
        at(req, view, "parts/orders"),
        ["orders", "fleet", "planet"],
        rows.length > 0
            ? html`<ul class="missions standing">
                  ${rows}
              </ul>`
            : html`<p class="quiet">
                  None yet. A standing order sends the same fleet again and again, whenever this
                  planet has the ships and resources for it.
              </p>`,
    );
}

/** `view.draft` is a form that was refused: it comes back as it was filled in. */
function NewOrder(req, view) {
    const { planet, player, draft, now } = view;
    const value = (name, otherwise = 0) => draft?.[name] ?? otherwise;
    const Amount = (name, label, more) =>
        html`<label>${label} <input type="number" name="${name}" value="${value(name)}" min="0" ${more} /></label>`;
    return html`<details ${draft && html`open`}>
        <summary>New standing order from ${planet.name}</summary>
        <form
            class="fleet"
            id="standing-form"
            ${hx({ post: at(req, view, "repeat"), target: "#main", swap: "innerHTML" })}
        >
            <fieldset>
                <legend>Ships of each flight</legend>
                ${SENT.map((id) =>
                    Amount(
                        `ship.${id}`,
                        html`${Sprite(req, id)} ${objectOf(id).title}
                            <small>${number(planet.units[id] ?? 0)}</small>`,
                    ),
                )}
            </fieldset>
            <fieldset>
                <legend>Orders</legend>
                <label
                    >Mission
                    <select name="type">
                        ${REPEATED.map(
                            (id) =>
                                html`<option value="${id}" ${id === value("type") && html`selected`}>
                                    ${MISSION_TYPES[id]}
                                </option>`,
                        )}
                    </select></label
                >
                <label
                    >Target
                    <input
                        name="to"
                        value="${value("to", "")}"
                        placeholder="1:42:8"
                        list="own-planets"
                        required
                /></label>
                <datalist id="own-planets">
                    ${player.planets
                        .filter((id) => id !== view.id)
                        .map((id) => html`<option value="${showCoordinate(parseCoordinate(id))}"></option>`)}
                </datalist>
                <label
                    >Speed
                    <select name="percent">
                        ${[100, 90, 80, 70, 60, 50, 40, 30, 20, 10].map(
                            (percent) =>
                                html`<option
                                    value="${percent}"
                                    ${String(percent) === String(value("percent", 100)) && html`selected`}
                                >
                                    ${percent} %
                                </option>`,
                        )}
                    </select></label
                >
                ${Amount("every", "Minutes between launches, at least", html`max="${LONGEST_PAUSE}"`)}
            </fieldset>
            <fieldset>
                <legend>Cargo of each flight</legend>
                ${RESOURCES.map((name) => Amount(`cargo.${name}`, name))}
            </fieldset>
            <fieldset>
                <legend>Always leave here</legend>
                ${RESOURCES.map((name) => Amount(`keep.${name}`, name))}
            </fieldset>
            <p class="quiet">
                The fleet sets out as soon as all of this is there, also while you are away, and again
                when it is back. Attacks stop when one is not won.
                ${
                    isProtected(player, now) &&
                    "Attacking another commander ends your protection. Pirates do not count."
                }
            </p>
            <button class="main">Repeat</button>
        </form>
    </details>`;
}

export const StandingPanel = (req, view) =>
    Panel(
        "Standing orders",
        html`${Orders(req, view)} ${NewOrder(req, view)}`,
        html` <small>at most ${MOST_ORDERS}; each flight takes one of ${fleetSlots(view.player)} slots</small>`,
    );
