// Messages pushed to open pages as HTML, from workflow tasks and triggers.
import { html } from "tagline:html";
import { countUnits } from "../rules/combat.js";
import { number } from "./parts.js";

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
