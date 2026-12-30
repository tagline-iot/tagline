// A player's browser, as far as a test needs one: cookies, the CSRF token of
// the page, htmx requests, and the page's event stream.
export class Commander {
    constructor(server, name) {
        this.server = server;
        this.name = name;
        this.id = name.toLowerCase();
        this.base = `${server.url}/fn/game/game`;
        this.cookies = new Map();
        this.events = [];
    }

    static async register(
        server,
        name,
        { password = "correct horse", race = "terran", character = "engineer" } = {},
    ) {
        const commander = new Commander(server, name);
        await commander.open("/register");
        const answer = await commander.post("/register", { name, password, race, character });
        if (answer.status !== 303)
            throw new Error(`register ${name}: ${answer.status} ${answer.text}`);
        await commander.home();
        return commander;
    }

    async home() {
        const page = await this.open("/");
        [, this.planet] = /\/p\/([\d-]+)\/overview/.exec(page.text);
        return page;
    }

    async fetch(path, options = {}) {
        const cookie = [...this.cookies].map(([name, value]) => `${name}=${value}`).join("; ");
        const answer = await fetch(
            path.startsWith("/fn/") ? this.server.url + path : this.base + path,
            {
                redirect: "manual",
                // The server closes every connection; bun may reuse it regardless.
                keepalive: false,
                ...options,
                headers: { cookie, ...options.headers },
            },
        );
        for (const line of answer.headers.getSetCookie()) {
            const [, name, value] = /^([^=]+)=([^;]*)/.exec(line);
            if (/max-age=0/i.test(line)) this.cookies.delete(name);
            else this.cookies.set(name, value);
        }
        return {
            status: answer.status,
            text: await answer.text(),
            location: answer.headers.get("location"),
        };
    }

    /** Loads a page as the location bar does, following redirects. */
    async open(path) {
        let answer = await this.fetch(path);
        for (let n = 0; answer.location && n < 5; n += 1)
            answer = await this.fetch(answer.location);
        this.csrf = /name="_csrf" value="([^"]+)"/.exec(answer.text)?.[1] ?? this.csrf;
        this.stream = /sse-connect="([^"]+)"/.exec(answer.text)?.[1].replaceAll("&amp;", "&");
        return answer;
    }

    /** An htmx request for a part of the page. */
    get(path) {
        return this.fetch(path, { headers: { "HX-Request": "true" } });
    }

    /** A plain form. */
    post(path, fields, headers = {}) {
        return this.fetch(path, {
            method: "POST",
            headers,
            body: new URLSearchParams({ _csrf: this.csrf, ...fields }),
        });
    }

    /** An order on a planet, as htmx sends it. */
    order(path, fields, planet = this.planet) {
        return this.fetch(`/p/${planet}/${path}`, {
            method: "POST",
            headers: { "HX-Request": "true", "X-CSRF-Token": this.csrf },
            body: new URLSearchParams(fields),
        });
    }

    async mustOrder(...order) {
        const answer = await this.order(...order);
        if (answer.status !== 200)
            throw new Error(`${order[0]}: ${answer.status} ${this.error(answer)}`);
        return answer;
    }

    error({ text }) {
        return /role="alert">([^<]+)</.exec(text)?.[1] ?? text.slice(0, 300);
    }

    /** Follows the stream of the page, as the sse extension does, and reconnects. */
    async listen() {
        if (!this.stream) await this.home();
        this.listening = true;
        let connected;
        const ready = new Promise((resolve) => (connected = resolve));
        this.reader = this.follow(connected);
        await ready;
    }

    async follow(connected) {
        let last;
        while (this.listening) {
            this.abort = new AbortController();
            try {
                const answer = await fetch(this.server.url + this.stream, {
                    signal: this.abort.signal,
                    headers: last ? { "Last-Event-ID": last } : {},
                });
                if (!answer.ok) throw new Error(`stream: ${answer.status} ${await answer.text()}`);
                connected();
                let buffer = "";
                const decoder = new TextDecoder();
                for await (const chunk of answer.body) {
                    buffer += decoder.decode(chunk, { stream: true });
                    const blocks = buffer.split("\n\n");
                    buffer = blocks.pop();
                    for (const block of blocks) {
                        const fields = Object.groupBy(
                            block.split("\n"),
                            (line) => line.split(":")[0],
                        );
                        const value = (name) =>
                            fields[name]?.map((line) => line.slice(name.length + 2)).join("\n");
                        if (!fields.data) continue;
                        last = value("id") ?? last;
                        this.events.push({
                            type: value("event"),
                            data: value("data"),
                            at: Date.now(),
                        });
                    }
                }
            } catch (error) {
                this.streamError = error;
            }
            await Bun.sleep(200);
        }
    }

    close() {
        this.listening = false;
        this.abort?.abort();
    }

    heard(type, text = "") {
        return this.events.find((event) => event.type === type && event.data.includes(text));
    }
}
