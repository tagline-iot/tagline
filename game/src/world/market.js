// The market: one resource for another, between commanders who need not know
// each other.
//
//   game_offers/<uuid> = { sellerId, sellerName, sellerFace, planetId, give,
//                          amount, want, price, at }
//
// What is offered leaves the planet at once, so nothing can be promised twice.
// When someone takes the offer, two convoys set out, one each way: missions of
// the type "trade", which belong to the market and use nobody's ships or fleet
// slots (world/missions/send.js).
import { randomUUID } from "tagline:crypto";
import { bargainProblem } from "../rules/friends.js";
import { add, covers, resources, subtract } from "../rules/resources.js";
import { tellWorld } from "./live.js";
import { sendConvoy } from "./missions/send.js";
import { ownPlanet, planetNow, savePlanet } from "./planets.js";
import { OFFERS, PLAYERS, read, refuse } from "./store.js";

const MOST_OFFERS = 5;

const only = (name, amount) => ({ ...resources(), [name]: amount });

export function postOffer(tx, { planetId, player, universe, now, ...bargain }) {
    const { give, want } = bargain;
    const [amount, price] = [Number(bargain.amount), Number(bargain.price)];
    const problem = bargainProblem({ give, amount, want, price });
    if (problem) refuse(problem);
    const open = tx.db.query(OFFERS, { where: [["sellerId", "==", player.id]], limit: 10 });
    if (open.docs.length >= MOST_OFFERS) refuse(`You can have ${MOST_OFFERS} offers at a time.`);
    const { planet, events } = ownPlanet(tx, planetId, player.id, universe, now);
    if (!covers(planet.resources, only(give, amount))) refuse(`There is not that much ${give}.`);
    const rest = subtract(planet.resources, only(give, amount));
    savePlanet(tx, planetId, { ...planet, resources: rest }, events);
    tx.db.create(OFFERS, randomUUID(), {
        sellerId: player.id,
        sellerName: player.name,
        sellerFace: player.face ?? null,
        planetId,
        give,
        amount,
        want,
        price,
        at: now,
    });
    tellWorld(tx, "market");
    return "Your offer is on the market.";
}

const offerOf = (tx, id) =>
    read(tx, OFFERS, String(id)) ?? refuse("Someone was faster: that offer is gone.");

/** The planet the seller traded from or, if it was lost since, the homeworld. */
function sellersPlanet(tx, { sellerId, planetId }, universe, now) {
    const current = planetNow(tx, planetId, universe, now);
    if (current?.planet.ownerId === sellerId) return { id: planetId, ...current };
    const { home } = read(tx, PLAYERS, sellerId);
    return { id: home, ...planetNow(tx, home, universe, now) };
}

export function takeOffer(tx, { planetId, player, offer: id, universe, now }) {
    const offer = offerOf(tx, id);
    if (offer.sellerId === player.id) refuse("That is your own offer.");
    const { planet, events } = ownPlanet(tx, planetId, player.id, universe, now);
    const price = only(offer.want, offer.price);
    if (!covers(planet.resources, price)) refuse(`There is not enough ${offer.want} here.`);
    const rest = subtract(planet.resources, price);
    savePlanet(tx, planetId, { ...planet, resources: rest }, events);
    tx.db.delete(OFFERS, String(id));
    const seller = sellersPlanet(tx, offer, universe, now);
    const buyer = { id: planetId, planet };
    const goods = only(offer.give, offer.amount);
    sendConvoy(tx, { from: seller, to: buyer, cargo: goods, universe, now });
    sendConvoy(tx, { from: buyer, to: seller, cargo: price, universe, now });
    tellWorld(tx, "market");
    return "Agreed. Both convoys are on their way.";
}

function giveBack(tx, id, offer, universe, now) {
    const { id: planetId, planet, events } = sellersPlanet(tx, offer, universe, now);
    const stores = add(planet.resources, only(offer.give, offer.amount));
    savePlanet(tx, planetId, { ...planet, resources: stores }, events);
    tx.db.delete(OFFERS, id);
    tellWorld(tx, "market");
}

export function withdrawOffer(tx, { player, offer: id, universe, now }) {
    const offer = offerOf(tx, id);
    if (offer.sellerId !== player.id) refuse("That is not your offer.");
    giveBack(tx, String(id), offer, universe, now);
    return "Your goods are back in your stores.";
}

/** Gives back what nobody wanted for a long time. */
export function expireOffer(tx, { id, universe, now }) {
    const offer = read(tx, OFFERS, id);
    if (offer) giveBack(tx, id, offer, universe, now);
}

const DEEDS = { offer: postOffer, take: takeOffer, withdraw: withdrawOffer };

export function deal(tx, { what, ...order }) {
    if (!Object.hasOwn(DEEDS, what)) refuse("There is no such order.");
    return DEEDS[what](tx, order);
}
