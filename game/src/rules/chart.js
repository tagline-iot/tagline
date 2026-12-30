// The map: where a coordinate is drawn. A galaxy is one spiral arm with
// system 1 at its centre; systems next to each other are neighbours on it,
// and since homes are founded from system 1 on, the inhabited part of a
// galaxy is in one place, however few the players are. A planet circles its
// star at a distance that grows with its position.
//
// The browser uses this file, too: deploy.sh puts it beside assets/map.js, so
// it imports nothing.
/** Between two systems, and between two turns of the arm. */
export const STEP = 60;
/** From the centre of one galaxy to the next. */
export const GAP = 1800;
/** Of a galaxy, with room around its last system. */
export const RADIUS = 800;
/** Of a system: its outermost orbit. */
export const ORBIT = 23;

const round = (value) => Math.round(value * 10) / 10;

export const centre = (galaxy) => ({ x: (galaxy - 1) * GAP, y: 0 });

export function systemAt({ galaxy, system }) {
    // The length of an Archimedean spiral up to an angle is STEP * angle^2 / 4 pi.
    // It begins half a step out: at the very centre its turns are too close.
    const angle = Math.sqrt(4 * Math.PI * (system - 0.5));
    const far = (STEP * angle) / (2 * Math.PI);
    const { x, y } = centre(galaxy);
    return { x: round(x + far * Math.cos(angle)), y: round(y + far * Math.sin(angle)) };
}

export function placeAt({ galaxy, system, position }) {
    const { x, y } = systemAt({ galaxy, system });
    // The golden angle keeps planets of one system apart.
    const angle = position * 2.4 + system;
    const far = 6 + ((ORBIT - 6) * position) / 15;
    return { x: round(x + far * Math.cos(angle)), y: round(y + far * Math.sin(angle)) };
}
