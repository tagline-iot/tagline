# Star Settlers

A multiplayer space strategy game in the browser that runs on tagline alone:
functions, documents, workflows, jobs and streams. It is there to prove that
they carry a real application, and to measure them.

Players sign up, raise buildings, research, build ships, and send them to
trade, spy, settle, recycle, attack or conquer. They chat with everyone or in private,
and see who is online. Everything goes on while nobody is
looking, and open pages hear of it at once. How each part is built, with code,
is in
[Building an application on functions](../docs/reference/functions-application-patterns.md).

## Start it

You need Zig, [bun](https://bun.sh), `curl` and `openssl`.

```sh
make tagline-game-build        # the server, and tagline-fn

TAGLINE_ADMIN_USER=admin TAGLINE_ADMIN_PASS=admin TAGLINE_HTTP_PORT=9080 \
TAGLINE_STREAM_SECRET=change-me TAGLINE_DB_PATH=/tmp/game/control.db \
    output/game/build/bin/tagline

# in another terminal
export TAGLINE_URL=http://127.0.0.1:9080 TAGLINE_ADMIN_USER=admin TAGLINE_ADMIN_PASS=admin
make tagline-game-deploy
```

Open <http://127.0.0.1:9080/fn/game/game/>, choose "I am new here", and order
a metal mine. To see pages updated live, sign up a second commander in a
private window, find the first one under Galaxy, and attack.

`deploy.sh` takes options, through `TAGLINE_GAME_DEPLOY_ARGS`:

| Option | Default | |
| --- | --- | --- |
| `--tenant` | `game` | The tenant to deploy to |
| `--speed` | 100 | How much faster than real time the universe runs |
| `--pirates` | 20 | Systems with a planet of pirates |
| `--round-ms` | 2000 | Pause between the rounds of a battle; set together with `--speed` |

Running it again deploys what changed and keeps the world.

## The map

The galaxy page has two tabs. **Map** shows every planet of all three
galaxies, **Table** one system. Each galaxy is a spiral with system 1 at its
centre.

- Drag to move, turn the wheel or pinch to zoom, or use the buttons. With the
  map in focus, the arrow keys, + and - do the same.
- Click a planet for its card. Click a star to go to its system: its table
  opens beside it, and its free places can be clicked, too.
- Spy, attack and the other missions open the fleet form in a window, so you
  stay where you are.
- Ships fly over the map as they move: your fleets, and those on their way to
  you. Fleets of others are not shown; that is what spying is for.

The map needs WebGL, which every current browser has. The table does not.

## Conquer a planet

Winning an attack brings loot. To take the planet itself, wear down its
loyalty, which works much as in Travian:

1. Research astrophysics to level 3 and have room for another planet: you may
   hold 2 at level 1, 3 at level 3, 4 at level 5.
2. Build **governor ships** (shipyard 8, impulse drive 5).
3. Send at least one with a strong escort on the mission **Conquer**. If you
   win and a governor survives, the planet loses 20 to 30 points of loyalty,
   however many governors were there.
4. Do it again. Loyalty starts at 100 and comes back by 2 points an hour,
   times the universe's fleet speed, so send the waves close together, each
   with its own governor. Each fleet needs a slot (computer technology).
5. At 0 the planet is yours. The last fleet stays there, and one governor
   ship is used up.

Buildings, stores and repaired defenses come with the planet, but what was
being built is lost. It starts with a loyalty of 50 to you, so defend it. The
former owner's fleets that are away fly to their homeworld.

A homeworld cannot be conquered. Pirates' planets can.

## Test and measure it

| Command | |
| --- | --- |
| `make tagline-game-test` | The rules, without a server; part of `make tagline-host-ci` |
| `make tagline-game-e2e` | The whole game on servers of its own, one with `kill -9` in the middle of a battle, and the pages in Firefox if there is one. About a minute after the build |
| `make tagline-game-bench` | 100 players: throughput, latency of events, restart. Options in `TAGLINE_GAME_BENCH_ARGS`, such as `--players 200 --seconds 20` |

## Layout

```text
src/rules/     prices, times, production, combat, loyalty: pure functions
src/world/     what may happen, and the documents it changes
src/views/     HTML
src/web/       sessions, and loading what pages show
src/tasks/     workflow steps, jobs and the trigger
src/app.js     the router
workflows/     queue, mission, return and absence
assets/        style sheet, sprites, fonts, two scripts (game.js, map.js), PixiJS
tools/         sprites.js draws the sprites from text (bun run sprites)
```

## Origin

The rules follow [OGameX](https://github.com/lanedirt/OGameX) (MIT, see
[LICENSE.ogamex](LICENSE.ogamex)): its objects, prices, formulas and combat,
written anew in JavaScript. Names, texts and pictures are this project's own;
nothing here comes from OGame or GameForge. The fonts are Press Start 2P and
VT323, under the SIL Open Font License. The map is drawn with
[PixiJS](https://pixijs.com) 8.24.0 (MIT, see
[assets/pixi-LICENSE.txt](assets/pixi-LICENSE.txt)), unchanged but for the
reference to its source map.
