// Firefox without a window, driven over WebDriver BiDi: for what only a real
// browser shows, such as where htmx puts an answer. FIREFOX names the program.
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

export const FIREFOX = process.env.FIREFOX ?? Bun.which("firefox");

// A new profile that asks nobody but the page.
const PREFERENCES = {
    "browser.startup.page": 0,
    "browser.startup.homepage_override.mstone": "ignore",
    "browser.newtabpage.enabled": false,
    "browser.shell.checkDefaultBrowser": false,
    "datareporting.policy.dataSubmissionEnabled": false,
    "app.update.enabled": false,
    "app.normandy.enabled": false,
    "network.captive-portal-service.enabled": false,
    "network.connectivity-service.enabled": false,
    "services.settings.server": "data:,",
};

export class Browser {
    static async start() {
        const browser = new Browser();
        browser.directory = mkdtempSync(join(tmpdir(), "tagline-firefox-"));
        const lines = Object.entries(PREFERENCES).map(
            ([name, value]) => `user_pref("${name}", ${JSON.stringify(value)});`,
        );
        writeFileSync(join(browser.directory, "user.js"), lines.join("\n"));
        browser.process = Bun.spawn(
            [
                FIREFOX,
                "--headless",
                "--no-remote",
                "--profile",
                browser.directory,
                "--width=1200",
                "--height=1300",
                "--remote-debugging-port=0",
                "about:blank",
            ],
            { stdout: "ignore", stderr: "pipe" },
        );
        try {
            await browser.connect();
        } catch (error) {
            await browser.stop();
            throw error;
        }
        return browser;
    }

    async connect() {
        const decoder = new TextDecoder();
        let text = "";
        let url;
        for await (const chunk of this.process.stderr) {
            text += decoder.decode(chunk, { stream: true });
            url = /WebDriver BiDi listening on (ws:\S+)/.exec(text)?.[1];
            if (url) break;
        }
        if (!url) throw new Error(`Firefox did not start:\n${text}`);
        this.waiting = new Map();
        this.errors = [];
        this.socket = new WebSocket(`${url}/session`);
        await new Promise((resolve, reject) => {
            this.socket.onopen = resolve;
            this.socket.onerror = reject;
        });
        this.socket.onmessage = ({ data }) => this.receive(JSON.parse(data));
        await this.send("session.new", { capabilities: {} });
        await this.send("session.subscribe", { events: ["log.entryAdded"] });
    }

    receive({ id, type, result, message, method, params }) {
        const call = this.waiting.get(id);
        this.waiting.delete(id);
        if (type === "error") call?.reject(new Error(message));
        else if (call) call.resolve(result);
        else if (method === "log.entryAdded" && params.type === "javascript")
            this.errors.push(params.text);
    }

    send(method, params) {
        const id = (this.last = (this.last ?? 0) + 1);
        this.socket.send(JSON.stringify({ id, method, params }));
        return new Promise((resolve, reject) => this.waiting.set(id, { resolve, reject }));
    }

    /** A tab with cookies of its own. */
    async tab() {
        const { userContext } = await this.send("browser.createUserContext", {});
        const { context } = await this.send("browsingContext.create", { type: "tab", userContext });
        return new Tab(this, context);
    }

    async stop() {
        this.process.kill();
        await this.process.exited;
        // Its helpers write to the profile until they end, too.
        rmSync(this.directory, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
    }
}

export class Tab {
    constructor(browser, context) {
        this.browser = browser;
        this.context = context;
    }

    open(url) {
        const { context } = this;
        return this.browser.send("browsingContext.navigate", { context, url, wait: "complete" });
    }

    /** Brings the tab to the front: browsers do not animate the others. */
    front() {
        return this.browser.send("browsingContext.activate", { context: this.context });
    }

    close() {
        return this.browser.send("browsingContext.close", { context: this.context });
    }

    /** Runs the body of a function in the page; its result has to be JSON. */
    async run(body) {
        const answer = await this.browser.send("script.evaluate", {
            expression: `JSON.stringify((() => {${body}})() ?? null)`,
            target: { context: this.context },
            awaitPromise: false,
        });
        if (answer.type === "exception") throw new Error(answer.exceptionDetails.text);
        return JSON.parse(answer.result.value);
    }

    /** The text of the first element, or null if there is none. */
    text(selector) {
        return this.run(`return document.querySelector(${JSON.stringify(selector)})?.innerText`);
    }

    /** Clicks the first element that `selector` names and that shows `text`. */
    async click(selector, text = "") {
        const found = await this.run(`
            const all = [...document.querySelectorAll(${JSON.stringify(selector)})];
            const one = all.find((element) => element.innerText.includes(${JSON.stringify(text)}));
            one?.click();
            return Boolean(one);`);
        if (!found) throw new Error(`no ${selector} with "${text}"`);
    }

    /** Fills a field as typing does. */
    type(selector, value) {
        return this.run(`
            const field = document.querySelector(${JSON.stringify(selector)});
            field.value = ${JSON.stringify(value)};
            field.dispatchEvent(new Event("input", { bubbles: true }));`);
    }

    async screenshot(path) {
        const { context } = this;
        const { data } = await this.browser.send("browsingContext.captureScreenshot", { context });
        writeFileSync(path, Buffer.from(data, "base64"));
    }
}
