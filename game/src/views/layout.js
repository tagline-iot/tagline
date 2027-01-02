// The page around everything: the menu, the messages and the stream.
import { html, hx, page, raw } from "tagline:html";
import { csrfField } from "tagline:htmx";
import { streamToken } from "tagline:events";
import { parseCoordinate, showCoordinate } from "../rules/fleet.js";
import { playerChannel } from "../world/live.js";
import { Unread } from "./chat.js";
import { Unseen } from "./space.js";
import { IdentityFields } from "./commander.js";
import { Face } from "./parts.js";
import { WarMark } from "./relations.js";
import { Banner, OpeningNote } from "./round.js";

export const PAGES = {
    overview: "Overview",
    buildings: "Buildings",
    research: "Research",
    shipyard: "Shipyard",
    defense: "Defense",
    fleet: "Fleet",
    galaxy: "Galaxy",
    diplomacy: "Diplomacy",
    market: "Market",
    chat: "Chat",
    reports: "Reports",
    ranking: "Ranking",
    commander: "Commander",
};

// Reached by the name in the header instead.
const UNLISTED = new Set(["commander"]);

const document = (req, title, body, options = {}) =>
    page(
        {
            title: `${title} · Star Settlers`,
            htmx: { extensions: ["sse"] },
            csrf: req.csrfToken,
            styles: [req.asset("game/game.css")],
            scripts: [req.asset("game/game.js")],
            ...options,
        },
        body,
    );

/** Swaps #main and puts the page's address into the location bar. */
export const PageLink = (path, label, { current = false } = {}) =>
    html`<a
        href="${path}"
        ${hx({ get: path, target: "#main", swap: "innerHTML", pushUrl: true })}
        ${current && html`aria-current="page"`}
        >${label}</a
    >`;

const Menu = (req, view) =>
    html`<nav id="menu">
        ${Object.entries(PAGES)
            .filter(([id]) => !UNLISTED.has(id))
            .map(
                ([id, label]) =>
                    html`${PageLink(req.url(`/p/${view.id}/${id}`), label, { current: id === view.page })}
                    ${id === "diplomacy" && WarMark(req, view)}
                    ${id === "chat" && Unread(req, view)}
                    ${id === "reports" && Unseen(req, view)}`,
            )}
    </nav>`;

const Planets = (req, view) =>
    html`<nav id="planets">
        ${view.player.planets.map((id) =>
            PageLink(req.url(`/p/${id}/${view.page}`), showCoordinate(parseCoordinate(id)), {
                current: id === view.id,
            }),
        )}
    </nav>`;

/** What #main holds; every page answer to htmx is this. */
export const Main = (req, view, body, { notice, error } = {}) =>
    html`${Menu(req, view)} ${Planets(req, view)} ${view.hud} ${Banner(req, view)}
    ${notice && html`<p class="notice" role="status">${notice}</p>`}
    ${error && html`<p class="notice error" role="alert">${error}</p>`}
    ${
        !view.player.race &&
        view.page !== "commander" &&
        html`<p class="notice">
            There are races now, and you may
            ${PageLink(req.url(`/p/${view.id}/commander`), "choose yours")}.
        </p>`
    }
    ${body}`;

/** The whole document, with the player's stream connected around #main. */
export const Shell = (req, view, main) => {
    const channel = playerChannel(view.player.id);
    const token = streamToken(channel, { ttlSeconds: 12 * 3600 });
    return document(
        req,
        PAGES[view.page],
        html`<div
            id="app"
            data-now="${view.now}"
            ${hx({ headers: { "X-Game-Version": req.assetVersion }, ext: "sse", sseConnect: `/stream/${req.context.tenant}/${channel}?replay=0&token=${token}` })}
        >
            <header>
                <strong class="logo">STAR SETTLERS</strong>
                <form method="post" action="${req.url("/logout")}">
                    ${csrfField(req)}
                    ${PageLink(req.url(`/p/${view.id}/commander`), html`${Face(req, view.player.face)} ${view.player.name}`)}
                    <button>Sign out</button>
                </form>
            </header>
            <ol id="toasts" ${hx({ sseSwap: "toast", swap: "afterbegin" })}></ol>
            <main id="main">${main}</main>
            <dialog id="modal" class="panel"></dialog>
        </div>`,
        {
            bodyAttributes: {
                // A stream token lives 12 hours, and not past a restart of a
                // server without TAGLINE_STREAM_SECRET: load a new page then.
                "hx-on:htmx:sse-error": raw("game.reconnect()"),
            },
        },
    );
};

export const SignIn = (req, { name = "", error, mode = "login", race, character, round } = {}) =>
    document(
        req,
        mode === "login" ? "Sign in" : "New commander",
        html`<main class="gate">
            <h1 class="logo">STAR SETTLERS</h1>
            <form class="panel ${mode}" method="post" action="${req.url(`/${mode}`)}">
                ${csrfField(req)}
                <h2>${mode === "login" ? "Sign in" : "New commander"}</h2>
                ${round && OpeningNote(round, Date.now())}
                ${error && html`<p class="notice error" role="alert">${error}</p>`}
                <label
                    >Commander
                    <input name="name" value="${name}" autocomplete="username" required autofocus
                /></label>
                <label
                    >Password
                    <input
                        name="password"
                        type="password"
                        minlength="8"
                        autocomplete="${mode === "login" ? "current-password" : "new-password"}"
                        required
                /></label>
                ${mode === "register" && IdentityFields(req, { race, character })}
                <button class="main">${mode === "login" ? "Sign in" : "Settle a planet"}</button>
                ${
                    mode === "login"
                        ? html`<a href="${req.url("/register")}">I am new here</a>`
                        : html`<a href="${req.url("/login")}">I have a planet</a>`
                }
            </form>
        </main>`,
    );

/** For an account without a commander in this round. */
export const JoinRound = (req, { round, error, race, character }) =>
    document(
        req,
        `Round ${round.number}`,
        html`<main class="gate">
            <h1 class="logo">STAR SETTLERS</h1>
            <form class="panel register" method="post" action="${req.url("/join")}">
                ${csrfField(req)}
                <h2>Round ${round.number}</h2>
                ${error && html`<p class="notice error" role="alert">${error}</p>`}
                ${OpeningNote(round, Date.now())}
                <p>
                    A new round, a new universe. Your name and password are the same; choose who you
                    are this time.
                </p>
                ${IdentityFields(req, { race, character })}
                <button class="main">Settle a planet</button>
            </form>
        </main>`,
    );
