// A tagline server of its own for a test: a free port, a directory of its
// own, and the game deployed to it. TAGLINE_BIN and TAGLINE_FN name the
// programs (`make tagline-game-e2e` builds and sets them).
import { mkdtempSync, openSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";

const root = join(import.meta.dir, "../..");
const BIN = process.env.TAGLINE_BIN ?? join(root, "output/game/build/bin/tagline");
const FN = process.env.TAGLINE_FN ?? join(root, "functions/zig-out/bin/tagline-fn");
const ADMIN = `Basic ${btoa("admin:admin")}`;

const freePort = () =>
    new Promise((resolve) => {
        const probe = createServer().listen(0, "127.0.0.1", () => {
            const { port } = probe.address();
            probe.close(() => resolve(port));
        });
    });

export class Server {
    static async start({ env = {}, deploy = [] } = {}) {
        const server = new Server();
        server.directory = mkdtempSync(join(tmpdir(), "tagline-game-"));
        server.port = await freePort();
        server.url = `http://127.0.0.1:${server.port}`;
        server.env = {
            ...process.env,
            TAGLINE_ADMIN_USER: "admin",
            TAGLINE_ADMIN_PASS: "admin",
            TAGLINE_URL: server.url,
            TAGLINE_FN: FN,
            TAGLINE_HTTP_PORT: String(server.port),
            TAGLINE_DB_PATH: join(server.directory, "control.db"),
            TAGLINE_LOG_DIR: join(server.directory, "logs"),
            TAGLINE_FRONTEND_PATH: server.directory,
            // Open pages stay connected over a restart.
            TAGLINE_STREAM_SECRET: "end-to-end",
            ...env,
        };
        try {
            await server.boot();
            await server.run([join(root, "game/deploy.sh"), "--bots", "0", ...deploy]);
        } catch (error) {
            await server.stop();
            throw error;
        }
        return server;
    }

    async boot() {
        const log = openSync(join(this.directory, "output.log"), "a");
        this.process = Bun.spawn([BIN], { env: this.env, stdout: log, stderr: log });
        for (let n = 0; n < 200; n += 1) {
            const up = await fetch(`${this.url}/healthz`).catch(() => null);
            if (up?.ok) return;
            await Bun.sleep(50);
        }
        throw new Error(`the server did not start:\n${this.log().slice(-2000)}`);
    }

    log() {
        return readFileSync(join(this.directory, "output.log"), "utf8");
    }

    async run(command) {
        const child = Bun.spawn(command, { env: this.env, stdout: "pipe", stderr: "pipe" });
        const [out, err, code] = await Promise.all([
            new Response(child.stdout).text(),
            new Response(child.stderr).text(),
            child.exited,
        ]);
        if (code !== 0) throw new Error(`${command.join(" ")} failed:\n${out}${err}`);
        return out;
    }

    /** Stops the server without a chance to finish anything, as a power cut does. */
    async kill() {
        this.process.kill("SIGKILL");
        await this.process.exited;
    }

    async stop() {
        if (this.process.exitCode === null) {
            this.process.kill("SIGTERM");
            await this.process.exited;
        }
        if (!process.env.GAME_KEEP) rmSync(this.directory, { recursive: true, force: true });
    }

    /** The admin API of the server. */
    async admin(method, path, body) {
        const answer = await fetch(this.url + path, {
            method,
            headers: { authorization: ADMIN },
            body: body === undefined ? undefined : JSON.stringify(body),
        });
        const text = await answer.text();
        if (!answer.ok) throw new Error(`${method} ${path}: ${answer.status} ${text}`);
        return text ? JSON.parse(text) : null;
    }

    async document(collection, id) {
        const answer = await fetch(`${this.url}/api/data/game/${collection}/${id}`, {
            headers: { authorization: ADMIN },
        });
        if (answer.status === 404) return null;
        const { data } = await answer.json();
        return data;
    }

    patch(collection, id, change) {
        return this.admin("PATCH", `/api/data/game/${collection}/${id}`, change);
    }

    /** Every document of a collection. */
    async all(collection) {
        const { docs } = await this.admin("POST", `/api/query/game/${collection}`, { limit: 100 });
        return docs;
    }
}

/** Waits until `check` returns something true, and returns it. */
export async function until(check, { seconds = 15, what = check } = {}) {
    const end = Date.now() + seconds * 1000;
    for (;;) {
        const value = await check();
        if (value) return value;
        if (Date.now() > end) throw new Error(`waited ${seconds} s for ${what}`);
        await Bun.sleep(25);
    }
}
