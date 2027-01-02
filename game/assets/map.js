// The map of the galaxy page, drawn with PixiJS (WebGL). The page holds no
// picture, only data in two live parts (views/chart.js): the planets, and the
// fleets the player may know of. This script draws them, and draws them again
// when htmx has swapped a part. What the user chose, the part of space in
// view, is kept here and survives both swaps and other pages.
//
// Everything is placed in pixels of the screen, from its place on the map and
// the view, so that sizes can be chosen for the eye: a planet grows on the way
// closer, but is never too small to hit nor larger than its picture is worth.
const version = new URL(import.meta.url).search;
const { Application, Assets, Container, Sprite, Text, Texture, TilingSprite } =
    await import("./pixi-8.24.0.min.mjs");
const { centre, GAP, ORBIT, placeAt, RADIUS, systemAt } = await import(
    `./rules/chart.js${version}`
);

const COLORS = { mine: 0xffd34d, other: 0x6fd3f2, friend: 0x7be08a, war: 0xff9a3d, pirates: 0xff6b6b, hostile: 0xff6b6b };
const LOOKS = ["desert", "jungle", "ocean", "ice", "gas"];
const POSITIONS = 15;
// Map units per pixel.
const CLOSEST = 0.04;
const START = 0.3;
const calm = matchMedia("(prefers-reduced-motion: reduce)");

const clamp = (value, least, most) => Math.min(most, Math.max(least, value));

// --- Pictures made here --------------------------------------------------------

function paint(size, draw) {
    const canvas = document.createElement("canvas");
    canvas.width = size;
    canvas.height = size;
    draw(canvas.getContext("2d"), size);
    return Texture.from(canvas);
}

const spot =
    (inner, color = "255,255,255") =>
    (context, size) => {
        const light = context.createRadialGradient(
            size / 2,
            size / 2,
            0,
            size / 2,
            size / 2,
            size / 2,
        );
        light.addColorStop(0, `rgba(${color},1)`);
        light.addColorStop(inner, `rgba(${color},.55)`);
        light.addColorStop(1, `rgba(${color},0)`);
        context.fillStyle = light;
        context.fillRect(0, 0, size, size);
    };

const ring = (width) => (context, size) => {
    context.strokeStyle = "#fff";
    context.lineWidth = width;
    context.beginPath();
    context.arc(size / 2, size / 2, size / 2 - width, 0, 2 * Math.PI);
    context.stroke();
};

/** The haze of a galaxy: soft clouds along the arms on which its systems lie. */
function haze(context, size) {
    const scale = size / (2 * RADIUS);
    spot(0.35, "60,84,170")(context, size);
    context.globalCompositeOperation = "lighter";
    for (let arm = 0; arm < 3; arm += 1)
        for (let step = 0; step < 60; step += 1) {
            const angle = arm * 2.1 + step * 0.085;
            const far = (60 + step * 10.5) * scale;
            const x = size / 2 + far * Math.cos(angle);
            const y = size / 2 + far * Math.sin(angle);
            const wide = (60 + step * 1.6) * scale;
            const cloud = context.createRadialGradient(x, y, 0, x, y, wide);
            cloud.addColorStop(0, arm === 1 ? "rgba(150,90,190,.10)" : "rgba(80,130,220,.10)");
            cloud.addColorStop(1, "rgba(0,0,0,0)");
            context.fillStyle = cloud;
            context.fillRect(x - wide, y - wide, 2 * wide, 2 * wide);
        }
}

// --- The scene ---------------------------------------------------------------------

const app = new Application();
const layers = {};
const art = {};
const view = { x: 0, y: 0, unit: START };
// Where the view is going; it follows in a few frames.
const goal = { ...view };
let width = 1;
let height = 1;
let host = null;
let here = null;

const galaxies = [];
const stars = [];
let planets = new Map();
let systems = [];
let flights = [];
const slots = [];
let marks;
let hovered = null;
let chosen = {};

const screenX = (x) => (x - view.x) / view.unit + width / 2;
const screenY = (y) => (y - view.y) / view.unit + height / 2;

function sprite(layer, texture, tint = 0xffffff) {
    const one = new Sprite({ texture, tint, anchor: 0.5 });
    layers[layer].addChild(one);
    return one;
}

function put(one, x, y, size) {
    one.position.set(x, y);
    one.width = size;
    one.height = size;
}

const label = (layer, text, fill, size = 18) => {
    const one = new Text({
        text,
        style: {
            fontFamily: "VT323",
            fontSize: size,
            fill,
            stroke: { color: 0x070a14, width: 4, join: "round" },
        },
        anchor: { x: 0.5, y: 0 },
    });
    layers[layer].addChild(one);
    return one;
};

async function build() {
    await app.init({
        preference: "webgl",
        background: 0x070a14,
        antialias: true,
        autoDensity: true,
        autoStart: false,
        resolution: Math.min(2, devicePixelRatio || 1),
        accessibilityOptions: { enabledByDefault: false, activateOnTab: false },
    });
    app.ticker.stop();
    for (const name of [
        "space",
        "orbits",
        "stars",
        "marks",
        "rings",
        "planets",
        "ways",
        "ships",
        "text",
    ]) {
        layers[name] = new Container();
        app.stage.addChild(layers[name]);
    }
    const looks = LOOKS.map((look) => `planet-${look}`);
    await Promise.all([document.fonts.load("18px VT323"), ...looks.map(picture)]);
    Object.assign(art, {
        glow: paint(64, spot(0.25)),
        dot: paint(32, (context) => {
            context.fillStyle = "#fff";
            context.beginPath();
            context.arc(16, 16, 14, 0, 2 * Math.PI);
            context.fill();
        }),
        ring: paint(128, ring(7)),
        orbit: paint(512, ring(2)),
        haze: paint(1024, haze),
        dash: paint(16, (context) => {
            context.fillStyle = "#fff";
            context.fillRect(0, 6, 9, 4);
        }),
        // A fleet whose ships are not known.
        unknown: paint(32, (context) => {
            context.fillStyle = "#fff";
            context.beginPath();
            for (const [x, y] of [
                [16, 2],
                [28, 28],
                [16, 21],
                [4, 28],
            ])
                context.lineTo(x, y);
            context.fill();
        }),
    });
    marks = { system: sprite("marks", art.orbit), place: sprite("marks", art.ring) };
    for (let n = 0; n < POSITIONS; n += 1) slots.push(sprite("marks", art.ring, 0x8b98bf));
    app.canvas.tabIndex = 0;
    app.canvas.setAttribute("role", "img");
    app.canvas.setAttribute("aria-label", "Map of the galaxies; the table lists the same planets");
    listen(app.canvas);
}

/** A picture of assets/sprites, sharp when enlarged. */
async function picture(name) {
    if (art[name]) return art[name];
    const texture = await Assets.load(
        new URL(`./sprites/${name}.png${version}`, import.meta.url).href,
    );
    texture.source.style.magFilter = "nearest";
    texture.source.style.minFilter = "linear";
    art[name] = texture;
    return texture;
}

/** The empty galaxies, once it is known how many there are. */
function buildGalaxies(count, size) {
    if (galaxies.length > 0) return;
    for (let galaxy = 1; galaxy <= count; galaxy += 1) {
        const cloud = sprite("space", art.haze);
        galaxies.push({
            ...centre(galaxy),
            cloud,
            name: label("text", `Galaxy ${galaxy}`, 0xffd34d, 24),
        });
        for (let system = 1; system <= size; system += 1) {
            // Stars differ a little in color and size, the same way every time.
            const dice = (system * 7919 + galaxy * 104729) % 97;
            const tint = [0xffe9b0, 0xfff6e0, 0xbcd4ff, 0xffc58a][dice % 4];
            stars.push({
                galaxy,
                system,
                ...systemAt({ galaxy, system }),
                scale: 0.75 + dice / 160,
                body: sprite("stars", art.glow, tint),
            });
        }
    }
}

const data = (name) => JSON.parse(host.querySelector(`script[data-of=${name}]`).textContent);
const drop = (...parts) => parts.forEach((part) => part?.destroy());

let drawn = {};
/** Reads a live part if htmx has put a new one there. */
function fresh(name) {
    const part = host.querySelector(`script[data-of=${name}]`);
    if (!part || drawn[name] === part) return null;
    drawn[name] = part;
    return data(name);
}

function readPlanets(found) {
    for (const { body, ring: owner, dot, name } of planets.values()) drop(body, owner, dot, name);
    for (const { orbit, name } of systems) drop(orbit, name);
    planets = new Map();
    const inhabited = new Map();
    for (const [id, name, kind, look] of found.planets) {
        const [galaxy, system, position] = id.split("-").map(Number);
        planets.set(id, {
            id,
            title: name,
            kind,
            ...placeAt({ galaxy, system, position }),
            ring: sprite("rings", art.ring, COLORS[kind]),
            dot: sprite("rings", art.dot, COLORS[kind]),
            body: sprite("planets", art[`planet-${look}`] ?? art["planet-gas"]),
            name: null,
        });
        inhabited.set(`${galaxy}:${system}`, { galaxy, system });
    }
    systems = [...inhabited].map(([title, coordinate]) => ({
        title,
        ...systemAt(coordinate),
        orbit: sprite("orbits", art.orbit, 0x5a6ca8),
        name: null,
    }));
    if (hovered && !planets.has(hovered.id)) hovered = null;
    else if (hovered) hovered = planets.get(hovered.id);
}

async function readFlights(found) {
    await Promise.all(found.map(({ ship }) => ship && picture(ship)));
    for (const { way, glow, body, name } of flights) drop(way, glow, body, name);
    flights = found.map((flight) => {
        const tint = COLORS[flight.kind];
        const way = new TilingSprite({ texture: art.dash, tint, height: 16, alpha: 0.75 });
        way.anchor.set(0, 0.5);
        layers.ways.addChild(way);
        return {
            ...flight,
            way,
            glow: sprite("ways", art.glow, tint),
            body: sprite(
                "ships",
                flight.ship ? art[flight.ship] : art.unknown,
                flight.ship ? 0xffffff : tint,
            ),
            name: label("text", "", tint, 20),
        };
    });
}

// --- One frame -----------------------------------------------------------------------

function drawSpace() {
    const { unit } = view;
    const inView = (x, y, room = 40) =>
        x > -room && y > -room && x < width + room && y < height + room;
    for (const { x, y, cloud, name } of galaxies) {
        put(cloud, screenX(x), screenY(y), (2.3 * RADIUS) / unit);
        // Close to the ground the haze would be a plain blue.
        cloud.alpha = clamp(0.35 + unit / 2, 0.45, 1);
        name.visible = unit > 1.1;
        name.position.set(screenX(x), Math.max(4, screenY(y - RADIUS) - 34));
    }
    const shine = clamp(9 / unit, 5, 90);
    for (const { x, y, scale, body } of stars) {
        const [left, top] = [screenX(x), screenY(y)];
        body.visible = inView(left, top, shine);
        if (body.visible) put(body, left, top, shine * scale);
    }
    for (const system of systems) {
        const [left, top] = [screenX(system.x), screenY(system.y)];
        const size = (2 * ORBIT) / unit;
        system.orbit.visible = unit < 1 && inView(left, top, size);
        if (system.orbit.visible) put(system.orbit, left, top, size);
        const named = unit < 0.75 && inView(left, top, size);
        if (named) system.name ??= label("text", system.title, 0x8b98bf, 18);
        if (system.name) {
            system.name.visible = named;
            system.name.position.set(left, top + size / 2 + 2);
        }
    }

    const size = planetSize();
    const small = size < 12;
    for (const planet of planets.values()) {
        const [left, top] = [screenX(planet.x), screenY(planet.y)];
        const seen = inView(left, top, size);
        const grown = planet === hovered ? 1.2 : 1;
        planet.dot.visible = seen && small;
        planet.ring.visible = seen && !small;
        planet.body.visible = seen && !small;
        if (seen && small) put(planet.dot, left, top, size * 0.8 * grown);
        else if (seen) {
            put(planet.ring, left, top, size * 1.45 * grown);
            put(planet.body, left, top, size * grown);
        }
        const named = seen && (unit < 0.24 || planet === hovered);
        if (named) planet.name ??= label("text", planet.title, COLORS[planet.kind], 20);
        if (planet.name) {
            planet.name.visible = named;
            planet.name.position.set(left, top + size * 0.75 * grown + 2);
        }
    }

    // What the panel beside the map is about.
    marks.system.visible = Boolean(chosen.system);
    const star = chosen.system && systemAt(chosen.system);
    if (star) put(marks.system, screenX(star.x), screenY(star.y), (2.25 * ORBIT) / unit);
    const planet = chosen.place && placeAt(chosen.place);
    marks.place.visible = Boolean(planet);
    if (planet) put(marks.place, screenX(planet.x), screenY(planet.y), size * 1.9);
    // The free places of that system, large enough to choose one.
    slots.forEach((slot, index) => {
        const place = { ...chosen.system, position: index + 1 };
        slot.visible = Boolean(star) && unit < 0.25 && !planets.has(idOf(place));
        if (!slot.visible) return;
        const { x, y } = placeAt(place);
        put(slot, screenX(x), screenY(y), size * 0.6);
    });
}

const idOf = ({ galaxy, system, position }) => `${galaxy}-${system}-${position}`;
const planetSize = () => clamp(7 / view.unit, 6, 96);
const serverNow = () => Date.now() + (window.game?.skew ?? 0);

function drawFlights() {
    const now = serverNow();
    for (const flight of flights) {
        const { from, to, end, takes, back, fighting } = flight;
        const [x1, y1, x2, y2] = [screenX(from.x), screenY(from.y), screenX(to.x), screenY(to.y)];
        const left = clamp((end - now) / takes, 0, 1);
        const share = back ? left : 1 - left;
        const [x, y] = [x1 + (x2 - x1) * share, y1 + (y2 - y1) * share];
        const angle = Math.atan2(y2 - y1, x2 - x1) + (back ? Math.PI : 0);

        // The way that is still to go, with dashes that run ahead of the ship.
        const [endX, endY] = back ? [x1, y1] : [x2, y2];
        flight.way.position.set(x, y);
        flight.way.rotation = angle;
        flight.way.width = Math.max(1, Math.hypot(endX - x, endY - y));
        flight.way.tilePosition.x = calm.matches ? 0 : (now / 40) % 16;
        const beat = fighting && !calm.matches ? 1 + 0.35 * Math.sin(now / 130) : 1;
        put(flight.glow, x, y, 74 * beat);
        flight.glow.alpha = 0.55;
        put(flight.body, x, y, flight.ship ? 40 : 26);
        // The pictures of ships look up.
        flight.body.rotation = angle + Math.PI / 2;
        const text = fighting
            ? `${flight.title}: in battle`
            : `${flight.title} ${window.game.left(end - now)}`;
        if (flight.name.text !== text) flight.name.text = text;
        flight.name.position.set(x, y - 46);

        // Nothing followed: the event was sent before this page was connected.
        flight.next ??= end + 3000;
        if (fighting || now < flight.next) continue;
        flight.next = now + 5000;
        drawn.flights?.dispatchEvent(new CustomEvent("late", { bubbles: true }));
    }
}

let frame = 0;
let last = 0;
/** Draws while something moves, and then stops until the next wake(). */
function draw(time) {
    frame = 0;
    if (!host?.isConnected) return;
    const passed = clamp(time - last, 0, 50);
    last = time;
    const ease = calm.matches ? 1 : 1 - Math.exp(-passed / 70);
    let moving = false;
    for (const key of ["x", "y", "unit"]) {
        const gap = goal[key] - view[key];
        const near = key === "unit" ? view.unit / 500 : view.unit / 4;
        if (Math.abs(gap) < near) view[key] = goal[key];
        else {
            view[key] += gap * ease;
            moving = true;
        }
    }
    drawSpace();
    drawFlights();
    app.render();
    if (moving || flights.length > 0) wake();
}

function wake() {
    if (!frame) frame = requestAnimationFrame(draw);
}

// --- Moving about -----------------------------------------------------------------------

const furthest = () => ((GAP * (galaxies.length - 1) + 2.3 * RADIUS) / width) * 1.1;

function jump(place) {
    Object.assign(goal, place);
    Object.assign(view, place);
    wake();
}

/** Zooms by `factor`, keeping the point (left, top) of the canvas where it is. */
function zoom(factor, left = width / 2, top = height / 2) {
    const unit = clamp(goal.unit * factor, CLOSEST, furthest());
    goal.x += (left - width / 2) * (goal.unit - unit);
    goal.y += (top - height / 2) * (goal.unit - unit);
    goal.unit = unit;
    wake();
}

function pan(dx, dy) {
    for (const one of [view, goal]) {
        one.x -= dx * view.unit;
        one.y -= dy * view.unit;
    }
    wake();
}

const BUTTONS = {
    in: () => zoom(1 / 1.7),
    out: () => zoom(1.7),
    here: () => Object.assign(goal, here, { unit: START }),
    all: () =>
        Object.assign(goal, { x: (GAP * (galaxies.length - 1)) / 2, y: 0, unit: furthest() }),
};

function button(event) {
    const target = event.target.closest?.("[data-map]")?.dataset.map;
    if (!target || !host?.isConnected) return;
    if (BUTTONS[target]) BUTTONS[target]();
    else
        Object.assign(goal, centre(Number(target)), {
            unit: (2.2 * RADIUS) / Math.min(width, height),
        });
    wake();
}

/** The nearest of `places` to a point of the canvas, if it is within `reach` pixels. */
function nearest(places, left, top, reach) {
    let best = null;
    for (const place of places) {
        const far = Math.hypot(screenX(place.x) - left, screenY(place.y) - top);
        if (far <= reach && (!best || far < best.far)) best = { place, far };
    }
    return best?.place ?? null;
}

const planetAt = (left, top) =>
    nearest(planets.values(), left, top, Math.max(12, planetSize() * 0.7));

function choose(left, top) {
    const load = (url) => window.htmx.ajax("GET", url, { target: "#place", swap: "innerHTML" });
    const planet = planetAt(left, top);
    if (planet) return load(`${host.dataset.place}?at=${planet.id}`);
    const free = chosen.system
        ? slots.flatMap((slot, index) => {
              const place = { ...chosen.system, position: index + 1 };
              return slot.visible ? [{ id: idOf(place), ...placeAt(place) }] : [];
          })
        : [];
    const slot = nearest(free, left, top, Math.max(12, planetSize() * 0.5));
    if (slot) return load(`${host.dataset.place}?at=${slot.id}`);
    const star = nearest(stars, left, top, Math.max(18, ORBIT / view.unit));
    if (!star) return undefined;
    // Far away the whole system is a dot: go there.
    if (goal.unit > 0.2) Object.assign(goal, { x: star.x, y: star.y, unit: 0.14 });
    wake();
    return load(`${host.dataset.stars}?view=map&galaxy=${star.galaxy}&system=${star.system}`);
}

function listen(canvas) {
    const fingers = new Map();
    let moved = 0;
    const point = (event) => {
        const box = canvas.getBoundingClientRect();
        return { x: event.clientX - box.left, y: event.clientY - box.top };
    };
    canvas.addEventListener("pointerdown", (event) => {
        if (event.button !== 0) return;
        if (fingers.size === 0) moved = 0;
        else moved = Infinity;
        fingers.set(event.pointerId, point(event));
        // Not for events a test makes up: there is no such pointer.
        if (event.isTrusted) canvas.setPointerCapture(event.pointerId);
    });
    canvas.addEventListener("pointermove", (event) => {
        const next = point(event);
        const finger = fingers.get(event.pointerId);
        if (!finger) {
            const planet = planetAt(next.x, next.y);
            if (planet === hovered) return;
            hovered = planet;
            canvas.style.cursor = planet ? "pointer" : "grab";
            wake();
            return;
        }
        const [a, b] = fingers.values();
        const span = () => (b ? Math.hypot(a.x - b.x, a.y - b.y) : 1);
        const before = span();
        const [dx, dy] = [next.x - finger.x, next.y - finger.y];
        moved += Math.hypot(dx, dy);
        Object.assign(finger, next);
        // With two fingers, each moves the map by half.
        pan(dx / fingers.size, dy / fingers.size);
        if (b) zoom(before / Math.max(1, span()), (a.x + b.x) / 2, (a.y + b.y) / 2);
    });
    canvas.addEventListener("pointerup", (event) => {
        const down = fingers.delete(event.pointerId);
        const { x, y } = point(event);
        if (down && moved < 6) choose(x, y);
    });
    canvas.addEventListener("pointercancel", (event) => fingers.delete(event.pointerId));
    canvas.addEventListener("pointerleave", () => {
        if (hovered) wake();
        hovered = null;
    });
    // Not passive, or the page would scroll while the map zooms.
    canvas.addEventListener(
        "wheel",
        (event) => {
            event.preventDefault();
            const { x, y } = point(event);
            const lines = event.deltaMode === 1 ? 32 : 1;
            zoom(Math.exp(clamp(event.deltaY * lines, -240, 240) * 0.002), x, y);
        },
        { passive: false },
    );
    canvas.addEventListener("keydown", (event) => {
        const act = {
            "+": () => zoom(1 / 1.4),
            "=": () => zoom(1 / 1.4),
            "-": () => zoom(1.4),
            ArrowLeft: () => pan(60, 0),
            ArrowRight: () => pan(-60, 0),
            ArrowUp: () => pan(0, 60),
            ArrowDown: () => pan(0, -60),
        }[event.key];
        if (!act) return;
        event.preventDefault();
        act();
    });
    document.addEventListener("click", button);
    new ResizeObserver(resize).observe(canvas.parentElement ?? document.body);
    window.addEventListener("resize", resize);
}

function resize() {
    if (!host?.isConnected) return;
    const box = host.getBoundingClientRect();
    if (box.width < 1 || (box.width === width && box.height === height)) return;
    width = box.width;
    height = box.height;
    app.renderer.resize(width, height);
    goal.unit = Math.min(goal.unit, furthest());
    wake();
}

// --- The page -------------------------------------------------------------------------------

const ready = build();

/** Brings the map up to date with the page. Runs after every swap; most change nothing. */
export async function show() {
    await ready;
    host = document.querySelector("#map");
    if (!host) return;
    if (app.canvas.parentElement !== host) {
        host.querySelector(".loading")?.remove();
        host.prepend(app.canvas);
    }
    const found = fresh("planets");
    if (found) {
        buildGalaxies(found.galaxies, found.systems);
        readPlanets(found);
    }
    resize();
    // Another system in the address: go there. A reload names the same one.
    const { galaxy, system } = host.dataset;
    const place = systemAt({ galaxy: Number(galaxy), system: Number(system) });
    if (place.x !== here?.x || place.y !== here?.y) {
        const first = here === null;
        here = place;
        if (first) jump({ ...place, unit: START });
        else Object.assign(goal, place);
    }
    const panel = document.querySelector("#place [data-place]")?.dataset.place;
    const [g, s, position] = panel?.split("-").map(Number) ?? [];
    chosen = panel
        ? {
              system: { galaxy: g, system: s },
              place: position && { galaxy: g, system: s, position },
          }
        : {};
    const flying = fresh("flights");
    if (flying) await readFlights(flying);
    wake();
}

// For tests, which cannot look at pixels.
export const probe = {
    view: () => ({ ...goal }),
    planet(id) {
        const planet = planets.get(id);
        if (!planet) return null;
        const box = app.canvas.getBoundingClientRect();
        const { title, kind } = planet;
        return { title, kind, x: box.left + screenX(planet.x), y: box.top + screenY(planet.y) };
    },
    flights: () =>
        flights.map(({ kind, ship, body, name }) => ({
            kind,
            ship,
            x: body.x,
            y: body.y,
            text: name.text,
        })),
};
