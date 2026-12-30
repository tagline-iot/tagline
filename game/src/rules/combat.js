// The battle, after OGameX's PhpBattleEngine (MIT; see ../../LICENSE.ogamex).
//
// Up to six rounds. In a round every unit fires at a random enemy, and again
// while rapid fire allows. Shields absorb first and are whole again in the
// next round; the hull keeps its damage. A hull below 70 % may explode, with
// a chance that grows with the damage. Units hit in a round still fire in it.
//
// fightRound() takes the state of the battle and returns the next one. The
// state is plain JSON, so a workflow can keep it between rounds:
//
//   { round, attacker: side, defender: side }
//   side = { research, traits, units: {id: count}, damaged: {id: [hull, ...]} }
//
// `damaged` lists the hulls that are not whole; the rest of the count is.
import { objectOf } from "./objects.js";
import { boost } from "./people.js";
import { add, resources, scale } from "./resources.js";

export const MAX_ROUNDS = 6;
export const DEFENSE_REPAIR = 0.7;
export const DEBRIS_SHARE = 0.3;
export const LOOT_SHARE = 0.5;

// 10 % for each level of the technology.
const boosted = (value, level = 0) => value + Math.trunc((value * level * 10) / 100);

/** What one unit brings to a battle with its owner's research and traits. */
export function fighter(id, research = {}, traits) {
    const { structure, shield, attack } = objectOf(id);
    const strong = (value, level, trait) => Math.trunc(boost(boosted(value, level), traits, trait));
    return {
        hull: strong(structure, research.armor_technology, "hull") / 10,
        shield: strong(shield, research.shielding_technology, "shield"),
        attack: strong(attack, research.weapon_technology, "attack"),
    };
}

export const side = (units, research = {}, traits = {}) => ({
    research,
    traits,
    units: present(units),
    damaged: {},
});

export const present = (units) =>
    Object.fromEntries(Object.entries(units ?? {}).filter(([, count]) => count > 0));

export const countUnits = (units) => Object.values(units).reduce((sum, count) => sum + count, 0);

// One side as arrays with an entry per unit, which is quick to fire at.
function deploy({ research, traits, units, damaged }) {
    const ids = Object.keys(units);
    const kinds = ids.map((id) => ({ id, ...fighter(id, research, traits) }));
    const size = countUnits(units);
    const kind = new Uint8Array(size);
    const hull = new Float64Array(size);
    const shield = new Float64Array(size);
    let at = 0;
    ids.forEach((id, k) => {
        const hulls = damaged[id] ?? [];
        for (let n = 0; n < units[id]; n += 1, at += 1) {
            kind[at] = k;
            hull[at] = hulls[n] ?? kinds[k].hull;
            shield[at] = kinds[k].shield;
        }
    });
    return { kinds, size, kind, hull, shield };
}

function fire(from, to, random) {
    // The chance that a unit of kind a fires again after hitting kind b.
    const again = from.kinds.map((a) =>
        to.kinds.map((b) => {
            const shots = objectOf(a.id).rapidfire?.[b.id] ?? 0;
            return shots > 0 ? 1 - 1 / shots : 0;
        }),
    );
    let hits = 0;
    let damage = 0;
    let absorbed = 0;
    for (let shooter = 0; shooter < from.size; shooter += 1) {
        const k = from.kind[shooter];
        const { attack } = from.kinds[k];
        for (;;) {
            const target = Math.floor(random() * to.size);
            const whole = to.kinds[to.kind[target]];
            // Less than 1 % of the shield bounces off, and ends the salvo.
            if (attack < 0.01 * whole.shield) break;
            const soaked = Math.min(attack, to.shield[target]);
            to.shield[target] -= soaked;
            to.hull[target] -= attack - soaked;
            hits += 1;
            damage += attack;
            absorbed += soaked;
            const left = to.hull[target] / whole.hull;
            if (left > 0 && left < 0.7 && random() < 1 - left) {
                to.hull[target] = 0;
                to.shield[target] = 0;
            }
            if (random() >= again[k][to.kind[target]]) break;
        }
    }
    return { hits, damage, absorbed };
}

function survivors({ kinds, size, kind, hull }, before) {
    const units = {};
    const damaged = {};
    for (let at = 0; at < size; at += 1) {
        if (hull[at] <= 0) continue;
        const { id, hull: whole } = kinds[kind[at]];
        units[id] = (units[id] ?? 0) + 1;
        if (hull[at] < whole) (damaged[id] ??= []).push(Math.round(hull[at] * 10) / 10);
    }
    return { research: before.research, traits: before.traits ?? {}, units, damaged };
}

const lost = (before, after) =>
    present(
        Object.fromEntries(
            Object.entries(before).map(([id, count]) => [id, count - (after[id] ?? 0)]),
        ),
    );

/** Fights one round: `{ state, report }`. */
export function fightRound(state, random) {
    const attacker = deploy(state.attacker);
    const defender = deploy(state.defender);
    const attack = attacker.size && defender.size ? fire(attacker, defender, random) : null;
    const defence = attacker.size && defender.size ? fire(defender, attacker, random) : null;
    const next = {
        round: state.round + 1,
        attacker: survivors(attacker, state.attacker),
        defender: survivors(defender, state.defender),
    };
    const report = {
        round: next.round,
        attacker: {
            ...attack,
            units: next.attacker.units,
            lost: lost(state.attacker.units, next.attacker.units),
        },
        defender: {
            ...defence,
            units: next.defender.units,
            lost: lost(state.defender.units, next.defender.units),
        },
    };
    return { state: next, report };
}

export const isOver = ({ round, attacker, defender }) =>
    round >= MAX_ROUNDS || !countUnits(attacker.units) || !countUnits(defender.units);

/** "attacker", "defender" or "draw". */
export function winner({ attacker, defender }) {
    const attackers = countUnits(attacker.units);
    const defenders = countUnits(defender.units);
    if (attackers && !defenders) return "attacker";
    return defenders && !attackers ? "defender" : "draw";
}

/** The metal and crystal that destroyed ships leave in orbit. Defenses leave none. */
export function debrisOf(...losses) {
    let sum = resources();
    for (const units of losses)
        for (const [id, count] of Object.entries(units))
            if (objectOf(id).kind === "ship")
                sum = add(sum, scale(objectOf(id).price, count * DEBRIS_SHARE));
    return { ...sum, deuterium: 0 };
}

/** The destroyed defenses that are repaired after the battle: 70 % of them, one by one. */
export function repaired(losses, random) {
    const back = {};
    for (const [id, count] of Object.entries(losses)) {
        if (objectOf(id).kind !== "defense") continue;
        for (let n = 0; n < count; n += 1)
            if (random() < DEFENSE_REPAIR) back[id] = (back[id] ?? 0) + 1;
    }
    return back;
}
