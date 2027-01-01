// The market page: what others offer, and a form to offer something.
import { html, hx } from "tagline:html";
import { dealFor, LEAST_OFFER } from "../rules/friends.js";
import { RESOURCES } from "../rules/resources.js";
import { Action, Ago, Face, Live, Panel, Resource } from "./parts.js";
import { Status, World } from "./status.js";

const at = (req, view, path) => req.url(`/p/${view.id}/${path}`);

export function Offers(req, view) {
    const { offers, player, planet, now } = view;
    const rows = offers.map(({ id, data }) => {
        const mine = data.sellerId === player.id;
        const good = dealFor(data);
        const short = planet.resources[data.want] < data.price;
        return html`<tr class="${mine && "mine"}">
            <td>${Face(req, data.sellerFace)} ${Status(view, data.sellerId)} ${data.sellerName}</td>
            <td>${Resource(data.give, data.amount)}</td>
            <td>${Resource(data.want, data.price, mine ? undefined : short)}</td>
            <td title="Compared with what mines yield">
                <span class="${good >= 1 ? "up" : "down"}">${Math.round(good * 100)}%</span>
            </td>
            <td>${Ago(data.at, now)}</td>
            <td>
                ${
                    mine
                        ? Action(
                              at(req, view, "market"),
                              "Withdraw",
                              { what: "withdraw", offer: id },
                              { kind: "small" },
                          )
                        : Action(
                              at(req, view, "market"),
                              "Take",
                              { what: "take", offer: id },
                              {
                                  kind: "small",
                                  cost: { [data.want]: data.price },
                                  have: planet.resources,
                              },
                          )
                }
            </td>
        </tr>`;
    });
    return Live(
        at(req, view, "parts/offers"),
        ["market"],
        Panel(
            "Market",
            rows.length > 0
                ? html`<table>
                      <thead>
                          <tr>
                              <th>Commander</th>
                              <th>You get</th>
                              <th>You pay</th>
                              <th>Value</th>
                              <th></th>
                              <th></th>
                          </tr>
                      </thead>
                      <tbody>
                          ${rows}
                      </tbody>
                  </table>`
                : html`<p class="quiet">Nobody offers anything.</p>`,
        ),
        { spreadMs: 1000 },
    );
}

const Goods = (name, label, chosen) =>
    html`<select name="${name}" aria-label="${label}">
        ${RESOURCES.map(
            (id) => html`<option value="${id}" ${id === chosen && html`selected`}>${id}</option>`,
        )}
    </select>`;

const Amount = (name, label) =>
    html`<input
        type="number"
        name="${name}"
        min="${LEAST_OFFER}"
        value="1000"
        aria-label="${label}"
        required
    />`;

export const MarketPage = (req, view) =>
    html`${World(req, Offers(req, view))}
    ${Panel(
        "Make an offer",
        html`<p class="quiet">
                What you offer leaves the stores of this planet now and comes back if you withdraw.
                Convoys bring both sides their goods; they need no ships of yours.
            </p>
            <form class="line" ${hx({ post: at(req, view, "market"), target: "#main" })}>
                <input type="hidden" name="what" value="offer" />
                I give ${Amount("amount", "Amount you give")}
                ${Goods("give", "What you give", "metal")} for ${Amount("price", "Amount you want")}
                ${Goods("want", "What you want", "crystal")}
                <button>Offer</button>
            </form>`,
    )}
    ${view.fleets}`;
