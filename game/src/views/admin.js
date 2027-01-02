// The page on which the administrator tunes the universe.
import { html, page } from "tagline:html";
import { csrfField } from "tagline:htmx";
import { GROUPS, valueOf } from "../rules/settings.js";
import { number, Panel } from "./parts.js";

const Field = ({ name, title, min, max, flag, fraction }, values, error) => {
    const value = valueOf(values, name);
    return html`<label class="setting">
        <span>${title}</span>
        ${
            flag
                ? html`<input type="checkbox" name="${name}" ${value && html`checked`} />`
                : html`<input
                      type="number"
                      name="${name}"
                      value="${value}"
                      min="${min}"
                      max="${max}"
                      step="${fraction ? "any" : "1"}"
                      required
                  />`
        }
        <small class="${error ? "alarm" : "quiet"}" ${error && html`role="alert"`}
            >${error ?? (flag ? "" : `${number(min) === "0" ? min : number(min)} to ${number(max)}`)}</small
        >
    </label>`;
};

/** The computer players, with the skill that follows the people around them. */
const Roster = (bots) => html`<details class="quiet">
    <summary>Skill of the computer players</summary>
    <table>
        <tr>
            <th>Name</th>
            <th>Character</th>
            <th>Skill, 0 to 100</th>
            <th>Now</th>
        </tr>
        ${bots.map(
            ({ name, character, skill, state }) => html`<tr>
                <td>${name}</td>
                <td>${character}</td>
                <td>${Math.round(skill * 100)}</td>
                <td>${state}</td>
            </tr>`,
        )}
    </table>
</details>`;

export const AdminPage = (req, { values, errors = {}, error, saved, facts }) =>
    page(
        { title: "Settings · Star Settlers", styles: [req.asset("game/game.css")] },
        html`<main id="main" class="settings">
            <header>
                <strong class="logo">STAR SETTLERS</strong>
                <a href="${facts.game}">to the game</a>
            </header>
            <h1>Settings</h1>
            <p class="quiet">
                Round ${facts.round}: ${number(facts.people)} players, ${facts.roster.length} computer players,
                ${number(facts.planets)} planets, ${number(facts.pirates)} of them held by pirates.
            </p>
            ${facts.roster.length > 0 && Roster(facts.roster)} ${saved && html`<p class="notice" role="status">Saved. Open pages follow with their next change.</p>`}
            ${error && html`<p class="notice error" role="alert">${error}</p>`}
            <form method="post" action="${req.url("/")}">
                ${csrfField(req)}
                ${GROUPS.map(({ title, about, fields }) =>
                    Panel(
                        title,
                        html`${about && html`<p class="quiet">${about}</p>`}
                        ${fields.map((field) => Field(field, values, errors[field.name]))}`,
                    ),
                )}
                <button class="main">Save</button>
            </form>
        </main>`,
    );
