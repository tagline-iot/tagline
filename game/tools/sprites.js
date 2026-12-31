// Draws the game's pictures into assets/sprites: original pixel art, made
// here from a few shapes and seeded dice, so that there is nothing to
// license. Run it with `bun run sprites` after a change; its output is
// committed, and the same input always draws the same files.
import { mkdirSync, writeFileSync } from "node:fs";
import { deflateSync } from "node:zlib";
import { DEFENSES, RESEARCH, SHIPS } from "../src/rules/objects.js";
import { CAPTAINS, CHARACTERS, RACES } from "../src/rules/people.js";
import { randomFrom } from "../src/rules/random.js";

const OUT = new URL("../assets/sprites/", import.meta.url);

// --- A canvas of RGBA pixels, written as PNG ------------------------------------

const rgb = (hex) => [1, 3, 5].map((at) => parseInt(hex.slice(at, at + 2), 16));
const shade = (hex, by) => rgb(hex).map((c) => Math.max(0, Math.min(255, Math.round(c * by))));

class Canvas {
    constructor(size) {
        this.size = size;
        this.pixels = new Uint8Array(size * size * 4);
    }
    set(x, y, color) {
        if (x < 0 || y < 0 || x >= this.size || y >= this.size) return;
        const [r, g, b] = typeof color === "string" ? rgb(color) : color;
        this.pixels.set([r, g, b, 255], (y * this.size + x) * 4);
    }
    has(x, y) {
        const inside = x >= 0 && y >= 0 && x < this.size && y < this.size;
        return inside && this.pixels[(y * this.size + x) * 4 + 3] > 0;
    }
    rect(x, y, w, h, color) {
        for (let j = y; j < y + h; j += 1) for (let i = x; i < x + w; i += 1) this.set(i, j, color);
    }
    disc(cx, cy, r, color) {
        for (let y = Math.floor(cy - r); y <= cy + r; y += 1)
            for (let x = Math.floor(cx - r); x <= cx + r; x += 1)
                if ((x - cx) ** 2 + (y - cy) ** 2 <= r * r) this.set(x, y, color);
    }
    /** Lit from the left: a block with a light and a dark edge. */
    block(x, y, w, h, color) {
        this.rect(x, y, w, h, color);
        this.rect(x, y, 1, h, shade(color, 1.35));
        this.rect(x, y, w, 1, shade(color, 1.35));
        this.rect(x + w - 1, y, 1, h, shade(color, 0.6));
    }
    outline(color) {
        const edge = [];
        for (let y = 0; y < this.size; y += 1)
            for (let x = 0; x < this.size; x += 1)
                if (
                    !this.has(x, y) &&
                    (this.has(x - 1, y) ||
                        this.has(x + 1, y) ||
                        this.has(x, y - 1) ||
                        this.has(x, y + 1))
                )
                    edge.push([x, y]);
        for (const [x, y] of edge) this.set(x, y, color);
    }
    save(name) {
        const { size, pixels } = this;
        const rows = Buffer.alloc(size * (size * 4 + 1));
        for (let y = 0; y < size; y += 1)
            rows.set(pixels.subarray(y * size * 4, (y + 1) * size * 4), y * (size * 4 + 1) + 1);
        const head = Buffer.alloc(13);
        head.writeUInt32BE(size, 0);
        head.writeUInt32BE(size, 4);
        head.set([8, 6, 0, 0, 0], 8);
        const png = Buffer.concat([
            Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
            chunk("IHDR", head),
            chunk("IDAT", deflateSync(rows, { level: 9 })),
            chunk("IEND", Buffer.alloc(0)),
        ]);
        writeFileSync(new URL(`${name}.png`, OUT), png);
    }
}

function chunk(type, data) {
    const body = Buffer.concat([Buffer.from(type), data]);
    const out = Buffer.alloc(body.length + 8);
    out.writeUInt32BE(data.length, 0);
    out.set(body, 4);
    out.writeUInt32BE(crc(body), body.length + 4);
    return out;
}

function crc(bytes) {
    let value = 0xffffffff;
    for (const byte of bytes) {
        value ^= byte;
        for (let bit = 0; bit < 8; bit += 1) value = (value >>> 1) ^ (value & 1 ? 0xedb88320 : 0);
    }
    return (value ^ 0xffffffff) >>> 0;
}

// --- Planets: a lit ball with bands or continents --------------------------------

const PLANETS = {
    desert: ["#c9813a", "#e3b062", "#8a4f24"],
    jungle: ["#2f7d4a", "#7fbf4d", "#1e5b63"],
    ocean: ["#2a6fb0", "#58b368", "#1d4c86"],
    ice: ["#9cc7e0", "#e8f4fa", "#6a93b8"],
    gas: ["#8a6bb5", "#c9a2d8", "#5d4590"],
};
const DITHER = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5];

function planet(look) {
    const canvas = new Canvas(32);
    const random = randomFrom(`planet-${look}`);
    const [base, land, dark] = PLANETS[look];
    const spots = Array.from({ length: 9 }, () => [random() * 32, random() * 32, 2 + random() * 5]);
    for (let y = 0; y < 32; y += 1)
        for (let x = 0; x < 32; x += 1) {
            const [dx, dy] = [(x - 15.5) / 14, (y - 15.5) / 14];
            const far = dx * dx + dy * dy;
            if (far > 1) continue;
            const banded = look === "gas" && Math.sin(y * 0.9 + Math.sin(x * 0.3) * 1.2) > 0.2;
            const spotted =
                look !== "gas" &&
                spots.some(([a, b, r]) => (x - a) ** 2 + ((y - b) * 1.5) ** 2 < r * r);
            const light = -dx * 0.55 - dy * 0.6 + Math.sqrt(1 - far) * 0.6;
            const step = light * 3 + (DITHER[(y % 4) * 4 + (x % 4)] / 16 - 0.5) * 0.8;
            const color = banded || spotted ? land : base;
            canvas.set(
                x,
                y,
                step < 0.2 ? shade(dark, 0.55) : shade(color, step < 1 ? 0.75 : step < 2 ? 1 : 1.2),
            );
        }
    canvas.outline("#0b1020");
    canvas.save(`planet-${look}`);
}

// --- Buildings: a few blocks each -------------------------------------------------

const STEEL = "#7c8aa5";
const DARK = "#4a546d";
const GLOW = "#ffd34d";

const BUILDINGS = {
    metal_mine: (c) => {
        c.block(3, 13, 18, 7, DARK);
        c.block(9, 4, 6, 9, STEEL);
        c.rect(11, 1, 2, 4, "#b0bccf");
        c.disc(6, 18, 2, "#c06a3a");
        c.disc(17, 18, 2, "#c06a3a");
    },
    crystal_mine: (c) => {
        c.block(3, 15, 18, 5, DARK);
        for (const [x, h] of [
            [6, 7],
            [10, 12],
            [15, 8],
        ]) {
            c.block(x, 15 - h, 4, h, "#4fc3e8");
            c.set(x, 15 - h, "#d8f7ff");
        }
    },
    deuterium_synthesizer: (c) => {
        c.block(2, 16, 20, 4, DARK);
        c.disc(7, 11, 4.5, "#3f8f8a");
        c.disc(16, 11, 4.5, "#3f8f8a");
        c.rect(5, 8, 2, 2, "#a8f0e4");
        c.rect(14, 8, 2, 2, "#a8f0e4");
        c.rect(10, 5, 3, 11, STEEL);
    },
    solar_plant: (c) => {
        c.rect(11, 12, 2, 8, STEEL);
        c.block(2, 4, 9, 9, "#2d5fb8");
        c.block(13, 4, 9, 9, "#2d5fb8");
        for (const x of [5, 8, 16, 19]) c.rect(x, 4, 1, 9, "#7fb2ff");
        c.rect(2, 8, 20, 1, "#7fb2ff");
    },
    fusion_plant: (c) => {
        c.block(2, 14, 20, 6, DARK);
        c.block(4, 5, 6, 10, STEEL);
        c.block(14, 5, 6, 10, STEEL);
        c.disc(12, 15, 3.5, "#ff7a3d");
        c.disc(12, 15, 1.5, GLOW);
    },
    metal_store: (c) => store(c, "#b9774a"),
    crystal_store: (c) => store(c, "#4fc3e8"),
    deuterium_store: (c) => store(c, "#3fae9c"),
    robot_factory: (c) => {
        c.block(2, 10, 20, 10, STEEL);
        c.block(4, 4, 3, 7, DARK);
        c.block(9, 6, 3, 5, DARK);
        for (const x of [4, 9, 14, 18]) c.rect(x, 14, 2, 3, GLOW);
        c.rect(16, 3, 2, 7, "#d8703f");
        c.rect(16, 3, 6, 2, "#d8703f");
    },
    shipyard: (c) => {
        c.block(2, 17, 20, 3, DARK);
        c.rect(3, 4, 2, 13, "#d8703f");
        c.rect(19, 4, 2, 13, "#d8703f");
        c.rect(3, 3, 18, 2, "#d8703f");
        c.block(9, 8, 6, 9, "#b0bccf");
        c.rect(11, 6, 2, 3, "#e8eef8");
        c.rect(7, 13, 2, 4, STEEL);
        c.rect(15, 13, 2, 4, STEEL);
    },
    research_lab: (c) => {
        c.block(3, 13, 18, 7, STEEL);
        c.disc(12, 12, 6.5, "#8fb8e8");
        c.rect(3, 14, 18, 6, STEEL);
        c.rect(8, 8, 2, 3, "#e8f6ff");
        for (const x of [5, 11, 17]) c.rect(x, 16, 2, 2, GLOW);
        c.rect(12, 2, 1, 4, "#e8eef8");
    },
    star_gate: (c) => {
        c.disc(12, 11, 9.5, STEEL);
        c.disc(12, 11, 7, "#241a52");
        c.disc(12, 11, 4.5, "#5a48c8");
        c.disc(12, 11, 2, "#cfe8ff");
        for (const [x, y] of [
            [11, 1],
            [2, 10],
            [20, 10],
            [4, 4],
            [18, 4],
        ])
            c.rect(x, y, 2, 2, GLOW);
        c.rect(4, 18, 16, 3, DARK);
    },
    nano_factory: (c) => {
        c.block(4, 5, 16, 15, "#3a3f5c");
        for (let y = 7; y < 19; y += 3)
            for (let x = 6; x < 18; x += 3) c.rect(x, y, 2, 2, (x + y) % 2 ? "#57e39b" : "#2a8f62");
    },
};

function store(canvas, color) {
    canvas.block(3, 6, 8, 14, color);
    canvas.block(13, 6, 8, 14, color);
    canvas.rect(3, 10, 18, 1, shade(color, 0.6));
    canvas.rect(3, 15, 18, 1, shade(color, 0.6));
    canvas.rect(5, 4, 4, 2, STEEL);
    canvas.rect(15, 4, 4, 2, STEEL);
}

// --- Ships: a hull grown from dice and mirrored -----------------------------------

const HULLS = ["#8fa3c4", "#a7b86a", "#c98f5a", "#7fb8b0", "#b07fb8", "#c46a6a"];

function ship(id, index) {
    const canvas = new Canvas(24);
    const random = randomFrom(`ship-${id}`);
    const color = HULLS[index % HULLS.length];
    // Later ships in the table are larger.
    const length = 12 + Math.min(9, index);
    const top = Math.floor((24 - length) / 2);
    let width = 1;
    for (let row = 0; row < length; row += 1) {
        const y = top + row;
        const share = row / length;
        width += share < 0.65 ? random() * 1.7 - 0.45 : random() * 1.6 - 1;
        width = Math.max(1, Math.min(3 + index * 0.6 + (share > 0.5 ? 2 : 0), width));
        const half = Math.round(width);
        for (let x = 0; x < half; x += 1) {
            const tone = x === half - 1 ? 0.65 : random() < 0.2 ? 0.8 : 1.05;
            canvas.set(12 + x, y, shade(color, tone * 0.85));
            canvas.set(11 - x, y, shade(color, tone * 1.1));
        }
    }
    canvas.rect(11, top + 3, 2, 3, "#8ff0ff");
    for (const x of [9, 14])
        if (canvas.has(x, top + length - 1) || random() < 0.7)
            canvas.rect(x, top + length, 1, 2, "#ff9b3d");
    canvas.rect(11, top + length, 2, 2, GLOW);
    canvas.outline("#0b1020");
    canvas.save(id);
}

// --- Defenses: a turret on a base ---------------------------------------------------

const BEAMS = {
    light_laser: "#ff5a5a",
    heavy_laser: "#ff3d8a",
    gauss_cannon: "#9fb4ff",
    ion_cannon: "#5ad8ff",
    plasma_turret: "#6dff8f",
    rocket_launcher: "#ffb04d",
};

function defense(id, index) {
    const canvas = new Canvas(24);
    const dome = id.endsWith("dome");
    if (dome) {
        const r = id.startsWith("large") ? 10 : 7;
        canvas.disc(11.5, 17, r, "#3d7fd0");
        canvas.disc(11.5, 17, r - 2, "#5fa8ee");
        canvas.rect(8, 17 - r + 3, 2, 3, "#e8f6ff");
        canvas.rect(0, 18, 24, 6, [0, 0, 0]);
        for (let y = 18; y < 24; y += 1)
            for (let x = 0; x < 24; x += 1) canvas.pixels[(y * 24 + x) * 4 + 3] = 0;
        canvas.block(11 - r, 18, 2 * r + 2, 3, DARK);
    } else {
        const barrels = 1 + (index % 3);
        const reach = 6 + index;
        canvas.block(5, 17, 14, 4, DARK);
        canvas.disc(11.5, 14, 4.5, STEEL);
        for (let n = 0; n < barrels; n += 1) {
            const x = Math.round(11 - (barrels - 1) * 2 + n * 4);
            canvas.rect(x, 14 - reach, 2, reach, "#b0bccf");
            canvas.rect(x, 13 - reach, 2, 2, BEAMS[id]);
        }
        canvas.rect(10, 13, 4, 2, BEAMS[id]);
    }
    canvas.outline("#0b1020");
    canvas.save(id);
}

// --- Research: a chip with a pattern of its own ----------------------------------------

function research(id, index) {
    const canvas = new Canvas(24);
    const random = randomFrom(`research-${id}`);
    const hue = ["#ffd34d", "#ff5a5a", "#5ad8ff", "#b48cff", "#6dff8f", "#ff9b3d", "#7fb2ff"][
        index % 7
    ];
    for (let n = 6; n < 18; n += 3) {
        canvas.rect(n, 1, 1, 22, "#8a94ad");
        canvas.rect(1, n, 22, 1, "#8a94ad");
    }
    canvas.block(3, 3, 18, 18, "#28304a");
    for (let y = 0; y < 6; y += 1)
        for (let x = 0; x < 3; x += 1)
            if (random() < 0.55) {
                const tone = shade(hue, random() < 0.3 ? 0.6 : 1);
                canvas.rect(6 + x * 2, 6 + y * 2, 2, 2, tone);
                canvas.rect(16 - x * 2, 6 + y * 2, 2, 2, tone);
            }
    canvas.save(id);
}

// --- Faces: a head of the race, in what the character wears ------------------------------

/** Two eyes, at the same place in every face so that glasses and visors fit. */
function eyes(c, white, pupil) {
    for (const x of [11, 18]) {
        c.rect(x, 14, 3, 2, white);
        c.rect(x + 1, 14, 1, 2, pupil);
    }
}

function ball(c, x, y, r, color) {
    c.disc(x, y, r, shade(color, 0.7));
    c.disc(x - 1, y - 1, r - 1, color);
}

const HEADS = {
    terran: (c, skin = "#d9a27a", hair = "#5b3a26") => {
        c.rect(13, 21, 6, 5, shade(skin, 0.75));
        ball(c, 16, 14.5, 7.5, skin);
        c.rect(9, 7, 14, 4, hair);
        c.rect(8, 9, 2, 6, hair);
        c.rect(22, 9, 2, 6, hair);
        eyes(c, "#ffffff", "#2a4a7a");
        c.rect(15, 16, 2, 2, shade(skin, 0.75));
        c.rect(13, 20, 6, 1, "#8a4a3a");
    },
    vorrak: (c, skin = "#5f9a45") => {
        c.rect(12, 20, 8, 6, shade(skin, 0.7));
        ball(c, 16, 13, 7.5, skin);
        c.block(10, 16, 12, 6, skin);
        for (const x of [10, 13, 16, 19])
            c.rect(x, 3 + Math.round(Math.abs(x - 14.5) / 3), 2, 4, "#c9582f");
        eyes(c, "#ffd34d", "#7a1010");
        c.rect(12, 17, 1, 1, "#22381a");
        c.rect(19, 17, 1, 1, "#22381a");
        c.rect(10, 19, 12, 1, "#22381a");
        for (const x of [11, 14, 17, 20]) c.rect(x, 20, 1, 2, "#f4f0dc");
    },
    zikk: (c, skin = "#c07a2c") => {
        c.rect(14, 21, 4, 5, shade(skin, 0.6));
        for (let y = 0; y < 14; y += 1) {
            const half = Math.round(8 - y * 0.42);
            c.rect(16 - half, 8 + y, half * 2, 1, shade(skin, y % 4 === 3 ? 0.75 : 1));
        }
        for (const [x, way] of [
            [12, -1],
            [19, 1],
        ])
            for (let n = 0; n < 6; n += 1) c.set(x + Math.round((way * n) / 2), 7 - n, "#3a220c");
        c.disc(11, 13.5, 3.2, "#7a1f3d");
        c.disc(20, 13.5, 3.2, "#7a1f3d");
        c.rect(10, 12, 1, 1, "#ff9fc0");
        c.rect(19, 12, 1, 1, "#ff9fc0");
        c.rect(13, 21, 2, 3, "#3a220c");
        c.rect(17, 21, 2, 3, "#3a220c");
    },
    sylith: (c, skin = "#8fcf8a", petals = "#e87fb0") => {
        c.rect(14, 20, 4, 6, "#4a7d3f");
        for (let n = 0; n < 9; n += 1) {
            const angle = Math.PI * (1 + n / 8);
            const [x, y] = [16 + Math.cos(angle) * 9, 13 + Math.sin(angle) * 8];
            c.disc(x, y, 2.6, n % 2 ? petals : shade(petals, 0.8));
        }
        ball(c, 16, 14, 7, skin);
        eyes(c, "#103018", "#c8ffd0");
        c.rect(14, 19, 4, 1, "#3f6b38");
    },
    quorl: (c, skin = "#58b8dc") => {
        const tones = [1.35, 1.1, 0.85, 0.65];
        for (let y = 4; y < 26; y += 1) {
            const half = Math.round(y < 14 ? 2 + (y - 4) * 0.65 : 8.5 - (y - 14) * 0.45);
            for (let x = -half; x < half; x += 1) {
                const facet = (x < 0 ? 0 : 2) + ((y + Math.abs(x)) % 9 < 4 ? 0 : 1);
                c.set(16 + x, y, shade(skin, tones[facet]));
            }
        }
        c.rect(11, 14, 3, 2, "#ffffff");
        c.rect(18, 14, 3, 2, "#ffffff");
        c.rect(15, 19, 2, 1, "#e8fbff");
    },
    axiom: (c, skin = "#93a0b8") => {
        c.rect(14, 21, 4, 5, DARK);
        c.rect(15, 2, 2, 5, STEEL);
        c.rect(14, 1, 4, 2, "#ff5a5a");
        c.block(8, 6, 16, 16, skin);
        c.block(6, 11, 2, 6, DARK);
        c.block(24, 11, 2, 6, DARK);
        c.rect(10, 13, 12, 4, "#161c2e");
        c.rect(11, 14, 3, 2, "#ff5a5a");
        c.rect(18, 14, 3, 2, "#ff5a5a");
        for (let x = 11; x < 21; x += 2) c.rect(x, 19, 1, 2, "#161c2e");
    },
};

const COATS = {
    admiral: ["#2b3f8c", "#1b2140"],
    engineer: ["#c9641f", "#33231a"],
    scientist: ["#dfe6f0", "#1d3440"],
    trader: ["#7a2f5e", "#2e1c33"],
    scout: ["#3f6b4a", "#16302a"],
    overseer: ["#6b5a2f", "#2b2718"],
};

/** What a character wears over the head. */
const GEAR = {
    admiral: (c) => {
        c.block(8, 3, 16, 5, "#2b3f8c");
        c.rect(7, 8, 18, 2, "#141a33");
        c.rect(14, 4, 4, 3, GLOW);
        c.rect(6, 26, 5, 2, GLOW);
        c.rect(21, 26, 5, 2, GLOW);
    },
    engineer: (c) => {
        for (let y = 2; y < 9; y += 1) {
            const half = Math.round(Math.sqrt(64 - (9 - y) ** 2));
            c.rect(16 - half, y, half * 2, 1, y < 5 ? "#ffd566" : "#ffc233");
        }
        c.rect(6, 9, 20, 2, "#d99a1a");
        c.rect(15, 2, 2, 7, "#fff0b0");
    },
    scientist: (c) => {
        for (const x of [9, 17]) {
            c.rect(x, 12, 6, 1, "#e8eef8");
            c.rect(x, 17, 6, 1, "#e8eef8");
            c.rect(x, 12, 1, 6, "#e8eef8");
            c.rect(x + 5, 12, 1, 6, "#e8eef8");
        }
        c.rect(15, 14, 2, 1, "#e8eef8");
    },
    trader: (c) => {
        c.block(10, 1, 12, 6, "#5a2146");
        c.rect(5, 7, 22, 2, "#3c1530");
        c.rect(10, 5, 12, 2, GLOW);
        for (const [x, y] of [
            [11, 25],
            [13, 27],
            [16, 28],
            [18, 27],
            [20, 25],
        ])
            c.rect(x, y, 2, 2, GLOW);
    },
    scout: (c) => {
        c.block(7, 12, 18, 5, "#3fd0c0");
        c.rect(9, 13, 6, 1, "#e0fffa");
        c.rect(5, 13, 2, 3, DARK);
        c.rect(25, 13, 2, 3, DARK);
    },
    overseer: (c) => {
        c.rect(5, 12, 3, 6, "#2b2f3d");
        c.rect(24, 12, 3, 6, "#2b2f3d");
        c.rect(6, 4, 20, 2, "#2b2f3d");
        c.rect(5, 5, 2, 8, "#2b2f3d");
        c.rect(25, 5, 2, 8, "#2b2f3d");
        c.rect(7, 19, 5, 1, "#2b2f3d");
        c.rect(12, 19, 2, 2, "#ff5a5a");
    },
};

const FRAME = "#0b1020";

/** A framed picture: the background, the shoulders, then what `draw` adds. */
function portrait(name, [coat, back], draw) {
    const canvas = new Canvas(32);
    for (let y = 0; y < 32; y += 1)
        for (let x = 0; x < 32; x += 1)
            canvas.set(x, y, shade(back, 1.5 - y / 40 + (DITHER[(y % 4) * 4 + (x % 4)] - 8) / 60));
    canvas.disc(16, 34, 12, shade(coat, 0.75));
    canvas.disc(15, 34, 11, coat);
    draw(canvas);
    for (let n = 0; n < 32; n += 1)
        for (const [x, y] of [
            [n, 0],
            [n, 31],
            [0, n],
            [31, n],
        ])
            canvas.set(x, y, FRAME);
    canvas.save(`face-${name}`);
}

const PIRATE_COATS = {
    vox: ["#5a1d1d", "#2e1410"],
    static: ["#3a3f5c", "#10263a"],
    magpie: ["#20222e", "#3d3a14"],
    null: ["#15171f", "#0d1f17"],
    ixx: ["#4a1f5e", "#2a0f2e"],
};
const PIRATE_HEADS = {
    vox: (c) => {
        HEADS.terran(c, "#c98a64", "#b5361c");
        c.disc(16, 21, 6, "#b5361c");
        c.rect(13, 18, 6, 1, "#5b1a10");
        c.rect(9, 11, 15, 1, "#111111");
        c.rect(17, 12, 5, 5, "#111111");
        c.rect(23, 17, 2, 2, GLOW);
    },
    static: (c) => {
        HEADS.terran(c, "#c9b0a0", "#dfe6f0");
        for (const [x, y] of [
            [5, 6],
            [8, 3],
            [13, 2],
            [18, 2],
            [23, 3],
            [26, 6],
        ])
            c.disc(x, y + 3, 2.6, "#dfe6f0");
        c.rect(5, 12, 4, 7, "#ff9b3d");
        c.rect(23, 12, 4, 7, "#ff9b3d");
        for (const [x, y] of [
            [3, 4],
            [28, 4],
            [2, 9],
            [29, 9],
        ])
            c.rect(x, y, 1, 3, "#8ff0ff");
    },
    magpie: (c) => {
        ball(c, 16, 13, 8, "#2b2f45");
        c.disc(16, 19, 5, "#e8eef8");
        eyes(c, "#ffffff", "#111111");
        for (let n = 0; n < 6; n += 1) c.rect(13 + Math.floor(n / 2), 17 + n, 6 - n, 1, GLOW);
        c.rect(12, 3, 2, 4, "#4a5178");
        c.rect(16, 2, 2, 4, "#4a5178");
        c.rect(12, 27, 8, 2, GLOW);
        c.rect(15, 28, 2, 2, "#ff5a8a");
    },
    null: (c) => {
        c.disc(16, 14, 11, "#262a38");
        c.rect(5, 14, 22, 14, "#262a38");
        c.disc(16, 15, 7.5, "#05070b");
        c.rect(9, 15, 14, 9, "#05070b");
        c.rect(11, 14, 3, 2, "#57e39b");
        c.rect(18, 14, 3, 2, "#57e39b");
    },
    ixx: (c) => {
        HEADS.zikk(c, "#9a4fc0");
        c.rect(10, 5, 12, 3, GLOW);
        for (const x of [10, 15, 20]) c.rect(x, 2, 2, 4, GLOW);
        c.rect(15, 5, 2, 2, "#ff5a5a");
    },
};

mkdirSync(OUT, { recursive: true });
for (const race of Object.keys(RACES))
    for (const character of Object.keys(CHARACTERS))
        portrait(`${race}-${character}`, COATS[character], (canvas) => {
            HEADS[race](canvas);
            GEAR[character](canvas);
        });
for (const captain of Object.keys(CAPTAINS))
    portrait(`captain-${captain}`, PIRATE_COATS[captain], PIRATE_HEADS[captain]);
Object.keys(PLANETS).forEach(planet);
for (const [id, draw] of Object.entries(BUILDINGS)) {
    const canvas = new Canvas(24);
    draw(canvas);
    canvas.outline("#0b1020");
    canvas.save(id);
}
SHIPS.forEach(ship);
DEFENSES.forEach(defense);
RESEARCH.forEach(research);
