// Messages pushed to open pages as HTML, by routes, workflow tasks and triggers
// (views/pushed.js). Small on purpose: these run often, and load no page.
import { html } from "tagline:html";
import { countUnits } from "../rules/combat.js";
import { ALLIANCE } from "../world/chat.js";
import { number, PageLink } from "./parts.js";

const Toast = (kind, body) => html`<li class="toast ${kind}">${body}</li>`;

export const RoundToast = (battle, { round, attacker, defender }) =>
    Toast(
        "battle",
        html`<b>${battle.place}, round ${round}</b> ${battle.attackerName} fired
            ${number(attacker.hits)} shots and lost ${number(countUnits(attacker.lost))} ships;
            ${battle.defenderName} fired ${number(defender.hits)} and lost
            ${number(countUnits(defender.lost))}.`,
    );

const ALARMS = new Set(["spied"]);

export const ReportToast = ({ kind, title }) => Toast(ALARMS.has(kind) ? "alarm" : "report", title);

/** An answer to htmx that puts `text` among the messages, wherever the rest goes. */
export const Notice = (text) =>
    html`<div hx-swap-oob="afterbegin:#toasts">${Toast("report", text)}</div>`;

/** For the allies of someone who is attacked. */
export const AllyToast = ({ ownerName, toName }, target) =>
    Toast(
        "alarm",
        html`<b>Your ally ${target} is under attack!</b> A fleet of ${ownerName} flies to ${toName}.
            Fleets on the mission Defend help, if they are there first.`,
    );

export const AttackToast = ({ ownerName, fromName, toName }) =>
    Toast(
        "alarm",
        html`<b>Attack!</b> A fleet of ${ownerName} from ${fromName} is on its way to ${toName}.`,
    );

/**
 * One message. The same HTML is on the page and in the event that adds it;
 * assets/game.js drops one whose id is there already.
 */
export const Message = ({ id, from, fromName, text, at: when }) =>
    html`<li id="msg-${id}" data-from="${from}">
        <time data-clock="${when}">${new Date(when).toISOString().slice(11, 16)}</time>
        <b>${fromName}</b> <span>${text}</span>
    </li>`;

/** A note about a message for a recipient on another page. */
export const MessageToast = (req, { from, fromName, to, text }, recipient) => {
    const room = to === ALLIANCE ? ALLIANCE : from;
    return html`<li class="toast report" data-chat="${room}">
        <b>${fromName}</b> ${to === ALLIANCE && html`<small>to the alliance</small>`} ${text}
        ${PageLink(req.url(`/p/${recipient.home}/chat?with=${room}`), "answer")}
    </li>`;
};
