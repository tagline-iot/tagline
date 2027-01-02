// Every mission, each in a file of its own:
//
//   objection(order)   why the fleet may not leave, or null
//   arrive(arrival)    what it does at its target, and where it goes from there
import * as attack from "./attack.js";
import * as colonize from "./colonize.js";
import * as conquer from "./conquer.js";
import * as defend from "./defend.js";
import * as deploy from "./deploy.js";
import * as recycle from "./recycle.js";
import * as spy from "./spy.js";
import * as trade from "./trade.js";
import * as transport from "./transport.js";

export const MISSIONS_BY_TYPE = {
    attack,
    conquer,
    transport,
    trade,
    defend,
    deploy,
    spy,
    colonize,
    recycle,
};
