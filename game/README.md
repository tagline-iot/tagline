# Star Settlers

A multiplayer space strategy game in the browser that runs on tagline alone:
functions, documents, workflows, jobs and streams. It is there to prove that
they carry a real application, and to measure them.

Players sign up, raise buildings, research, build ships, and send them to
trade, spy, settle, recycle or attack. They chat with everyone or in private,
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

## Test and measure it

| Command | |
| --- | --- |
| `make tagline-game-test` | The rules, without a server; part of `make tagline-host-ci` |
| `make tagline-game-e2e` | The whole game on servers of its own, one with `kill -9` in the middle of a battle, and the pages in Firefox if there is one. About a minute after the build |
| `make tagline-game-bench` | 100 players: throughput, latency of events, restart. Options in `TAGLINE_GAME_BENCH_ARGS`, such as `--players 200 --seconds 20` |

## Layout

```text
src/rules/     prices, times, production, combat: pure functions
src/world/     what may happen, and the documents it changes
src/views/     HTML
src/web/       sessions, and loading what pages show
src/tasks/     workflow steps, jobs and the trigger
src/app.js     the router
workflows/     queue, mission, return and absence
assets/        style sheet, sprites, fonts, and one small script
tools/         sprites.js draws the sprites from text (bun run sprites)
```

## Origin

The rules follow [OGameX](https://github.com/lanedirt/OGameX) (MIT, see
[LICENSE.ogamex](LICENSE.ogamex)): its objects, prices, formulas and combat,
written anew in JavaScript. Names, texts and pictures are this project's own;
nothing here comes from OGame or GameForge. The fonts are Press Start 2P and
VT323, under the SIL Open Font License.
