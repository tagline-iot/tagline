// A live board on htmx (ADR-0010): cards added on any page appear on every
// open page. Deploy with deploy.sh board, then open /fn/<tenant>/board/.
//
// - GET  /          the page, or the list alone for htmx (render)
// - POST /cards     adds a card; an empty text re-renders the form (422)
// - DELETE /cards/:id
// - GET  /count     the card count, refreshed by the "cards-changed" event
// - POST /clear     removes every card, then navigates home (HX-Location)
//
// Forms and htmx requests carry a CSRF token (csrf()); new cards reach
// every page over SSE from stream:board, with a token the page mints.
import { Router } from "tagline:http";
import { html, page, hx, raw } from "tagline:html";
import { htmx, render, csrf } from "tagline:htmx";
import { db } from "tagline:data";
import { publish, streamToken } from "tagline:events";
import { secrets } from "tagline:secrets";
import { randomUUID } from "tagline:crypto";

const app = new Router();
app.use(htmx(), csrf({ secret: () => secrets.require("board-csrf") }));

const Card = (req, card) =>
    html`<li id="card-${card.id}">
        ${card.text}
        <button
            ${hx({ delete: req.url(`/cards/${card.id}`), target: "closest li", swap: "outerHTML", confirm: "Remove this card?" })}
        >
            ×
        </button>
    </li>`;

const Cards = (req, cards) =>
    html`<ul
        id="cards"
        ${hx({
            ext: "sse",
            sseConnect: `/stream/${req.context.tenant}/board?token=${streamToken("board", { ttlSeconds: 4 * 3600 })}`,
            sseSwap: "card",
            swap: "beforeend",
        })}
    >
        ${cards.map((card) => Card(req, card))}
    </ul>`;

const Form = (req, { text = "", error } = {}) =>
    html`<form ${hx({ post: req.url("/cards"), target: "this", swap: "outerHTML" })}>
        <input name="text" value="${text}" placeholder="A new card" autofocus />
        <button>Add</button>
        ${error && html`<p class="error">${error}</p>`}
    </form>`;

const Count = (n) => html`${n} card${n === 1 ? "" : "s"}`;

async function allCards() {
    const result = await db.query("cards", { orderBy: ["createdAt", "asc"], limit: 200 });
    return result.docs.map((doc) => ({ id: doc.id, ...doc.data }));
}

app.get("/", async (req, res) => {
    const cards = await allCards();
    return render(req, res, {
        fragment: () => Cards(req, cards),
        page: () =>
            page(
                {
                    title: "Board",
                    htmx: { extensions: ["sse"] },
                    csrf: req.csrfToken,
                    // Tokens die with a restart unless TAGLINE_STREAM_SECRET is set: reload then.
                    bodyAttributes: {
                        "hx-on:htmx:sse-error": raw("setTimeout(() => location.reload(), 5000)"),
                    },
                    head: html`<style>
                        body {
                            font: 16px system-ui;
                            max-width: 40em;
                            margin: 2em auto;
                        }
                        .error {
                            color: #b00;
                        }
                    </style>`,
                },
                html` <h1>
                        Board
                        <small
                            ${hx({ get: req.url("/count"), trigger: "load, cards-changed from:body" })}
                        ></small>
                    </h1>
                    ${Form(req)} ${Cards(req, cards)}
                    <button ${hx({ post: req.url("/clear"), confirm: "Remove every card?" })}>
                        Clear
                    </button>`,
            ),
    });
});

app.get("/count", async () => Count((await allCards()).length));

app.post("/cards", async (req, res) => {
    const text = String(req.body?.text ?? "").trim();
    if (!text || text.length > 200) {
        // 422 keeps htmx's target: the form re-renders with the message.
        return res.status(422).send(Form(req, { text, error: "A card needs 1-200 characters." }));
    }
    const card = { id: randomUUID(), text, createdAt: Date.now() };
    await db.create("cards", card.id, { text, createdAt: card.createdAt });
    // Every open page, this one included, appends the card from the stream.
    publish("stream:board", "card", String(Card(req, card)));
    res.hx.trigger("cards-changed");
    return Form(req);
});

app.delete("/cards/:id", async (req, res) => {
    await db.delete("cards", req.params.id);
    res.hx.trigger("cards-changed");
    return "";
});

app.post("/clear", async (req, res) => {
    for (const card of await allCards()) await db.delete("cards", card.id);
    return res.redirect(req.url("/"));
});

export const handler = app.handler();
