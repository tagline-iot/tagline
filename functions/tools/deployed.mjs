// The server, which deployed function a local file is, and deploying it
// again: shared by tagline-debug.mjs and tagline-deploy.mjs.
//
// Environment: TAGLINE_URL (http://127.0.0.1:9080), TAGLINE_ADMIN_USER and
// TAGLINE_ADMIN_PASS (admin/admin), TAGLINE_TENANT (acme unless annotated), TAGLINE_FN
// (functions/zig-out/bin/tagline-fn).
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, dirname, extname, join, resolve, sep } from "node:path";
import { createInterface } from "node:readline/promises";
import { fileURLToPath } from "node:url";

export const base = (process.env.TAGLINE_URL || "http://127.0.0.1:9080").replace(/\/$/, "");
export const adminUser = process.env.TAGLINE_ADMIN_USER || "admin";
export const adminPass = process.env.TAGLINE_ADMIN_PASS || "admin";
export const admin = "Basic " + Buffer.from(`${adminUser}:${adminPass}`).toString("base64");
const configuredTenant = process.env.TAGLINE_TENANT;
export let tenant = configuredTenant || "acme";

export const fail = (message) => {
    console.error(`error: ${message}`);
    process.exit(1);
};

/** A request to the admin API: {status, json, text}. */
export async function api(method, path, body) {
    const response = await fetch(`${base}${path}`, {
        method,
        headers: { authorization: admin, "content-type": "application/json" },
        body: body === undefined ? undefined : JSON.stringify(body),
    }).catch((err) => fail(`cannot reach ${base}: ${err.cause?.code || err.message}. Is the server running?`));
    const text = await response.text();
    let json = null;
    try {
        json = JSON.parse(text);
    } catch {}
    return { status: response.status, json, text };
}

/** One question in the terminal; "" without one. */
export async function ask(question) {
    if (!process.stdin.isTTY) return "";
    const prompt = createInterface({ input: process.stdin, output: process.stdout });
    const answer = (await prompt.question(question)).trim();
    prompt.close();
    return answer;
}

// Which function a file was deployed as, per server and tenant, kept outside
// the repository: the server does not know file names.
const linksFile = join(process.env.XDG_CACHE_HOME || join(homedir(), ".cache"), "tagline-debug", "links.json");
const linkKey = (file) => `${base} ${tenant} ${file}`;
function readLinks() {
    try {
        return JSON.parse(readFileSync(linksFile, "utf8"));
    } catch {
        return {};
    }
}
function forget(file) {
    const links = readLinks();
    if (!(linkKey(file) in links)) return;
    delete links[linkKey(file)];
    writeFileSync(linksFile, JSON.stringify(links, null, 2) + "\n");
}

/** Whether `source` exports `name`, as a function's entry exports its handler. */
const exportsName = (source, name) =>
    new RegExp(`export\\s+(async\\s+)?(function\\*?|const|let|var|class)\\s+${name}\\b|export\\s*\\{[^}]*\\b${name}\\b[^}]*\\}`).test(source);

/** Optional source annotation for a function whose deployed name differs from its file name. */
function functionIdentity(file) {
    const source = readFileSync(file, "utf8");
    const line = source.match(/^\s*\/\/\s*@tagline-function\s+([^\r\n]+)$/m)?.[1];
    if (!line) return null;
    const values = Object.fromEntries([...line.matchAll(/([a-z]+)=([a-z0-9_-]+)/g)].map((match) => [match[1], match[2]]));
    return values.name ? { name: values.name, tenant: values.tenant } : null;
}

/**
 * The file next to `file`, or one directory up, that imports it and exports
 * `handler`: the entry of the function `file` belongs to.
 */
function importerOf(file, handler) {
    for (const directory of [dirname(file), dirname(dirname(file))]) {
        for (const name of readdirSync(directory)) {
            const candidate = join(directory, name);
            if (candidate === file || !/\.m?js$/.test(name) || name.endsWith(".debug.mjs")) continue;
            const source = readFileSync(candidate, "utf8");
            if (!exportsName(source, handler)) continue;
            const imports = [...source.matchAll(/\b(?:from|import)\s*\(?\s*["'](\.{1,2}\/[^"']+)["']/g)].map((match) => match[1]);
            if (imports.some((specifier) => resolve(directory, specifier) === file)) return candidate;
        }
    }
    return null;
}

/** The file a function was last deployed or debugged from, other than `file`. */
function linkedEntry(name, file) {
    const prefix = linkKey("");
    for (const [key, linked] of Object.entries(readLinks())) {
        const entry = key.slice(prefix.length);
        if (key.startsWith(prefix) && linked === name && entry !== file && existsSync(entry)) return entry;
    }
    return null;
}

export function remember(file, name) {
    const links = readLinks();
    if (links[linkKey(file)] === name) return;
    links[linkKey(file)] = name;
    mkdirSync(dirname(linksFile), { recursive: true });
    writeFileSync(linksFile, JSON.stringify(links, null, 2) + "\n");
}

/** The file, made absolute: {file, source, hash}. */
export function readSource(argument) {
    if (!argument) fail("give the function's file");
    if (!existsSync(argument)) fail(`no such file: ${argument}`);
    const file = realpathSync(argument);
    const source = readFileSync(file);
    return { file, source, hash: createHash("sha256").update(source).digest("hex") };
}

/** A deployed version: {source, entry?, modules?, manifest, ...}. */
export async function versionOf(fn) {
    const version = await api("GET", `/api/functions/${tenant}/${fn.name}/versions/${fn.version}`);
    if (version.status !== 200) fail(`reading ${fn.name}@${fn.version}: ${version.status} ${version.text}`);
    return version.json;
}

/** Whether the files on disk are the deployed version's, with `entryFile` as its entry. */
function sameFiles(entryFile, version) {
    const read = (path) => (existsSync(path) ? readFileSync(path, "utf8") : null);
    if (read(entryFile) !== version.source) return false;
    return Object.entries(version.modules ?? {}).every(([path, source]) => read(resolve(dirname(entryFile), path)) === source);
}

/**
 * The deployed function a file belongs to, from GET /api/functions/:tenant:
 * {fn, entryFile, same}. `entryFile` is the file deployed as the function:
 * the file itself, or, for a file the function imports (ADR-0006 Bundles),
 * the function's entry. `same` says whether the deployed files are the
 * ones on disk. Tried in order: the same content; the function this file
 * was deployed or debugged as before; a function that imports the file;
 * the optional @tagline-function source annotation; the function named like
 * the file; the answer to a question in the terminal. The function is
 * remembered for the entry.
 */
export async function findFunction(file, hash) {
    const identity = functionIdentity(file);
    if (!configuredTenant && identity?.tenant) tenant = identity.tenant;
    const listed = await api("GET", `/api/functions/${tenant}`);
    if (listed.status !== 200) fail(`listing ${tenant}'s functions: ${listed.status} ${listed.text}`);
    const deployed = listed.json.functions;
    const named = (name) => deployed.find((item) => item.name === name);
    const found = async (fn, file) => {
        const version = await versionOf(fn);
        // One of the function's own files: its entry is found from the
        // file's path in the bundle (./todo/state.js is <dir>/todo/state.js).
        let entryFile = file;
        for (const path of Object.keys(version.modules ?? {})) {
            if (path.startsWith("./") && file.endsWith(sep + path.slice(2))) {
                entryFile = resolve(file.slice(0, file.length - (path.length - 2)), version.entry);
                break;
            }
        }
        // Not one of the deployed files (the function was one file, or this
        // file is new): the function's entry is still the file it was last
        // deployed or debugged from, when there is one.
        if (entryFile === file && version.source !== readFileSync(file, "utf8")) entryFile = linkedEntry(fn.name, file) ?? file;
        // An entry exports the handler; a file that does not is imported by it.
        const handler = fn.manifest?.handler ?? "handler";
        if (!exportsName(readFileSync(entryFile, "utf8"), handler)) entryFile = importerOf(file, handler) ?? entryFile;
        if (entryFile !== file) forget(file);
        remember(entryFile, fn.name);
        return { fn, entryFile, same: sameFiles(entryFile, version) };
    };

    const exact = deployed.find((item) => item.sha256 === hash);
    if (exact) {
        remember(file, exact.name);
        return { fn: exact, entryFile: file, same: true };
    }
    const links = readLinks();
    const linked = named(links[linkKey(file)]);
    if (linked) return found(linked, file);
    // A file imported by a function deployed from another file.
    const prefix = linkKey("");
    for (const [key, name] of Object.entries(links)) {
        const fn = key.startsWith(prefix) && named(name);
        if (!fn) continue;
        const entryFile = key.slice(prefix.length);
        const version = await versionOf(fn);
        if (Object.keys(version.modules ?? {}).some((path) => resolve(dirname(entryFile), path) === file)) {
            return { fn, entryFile, same: sameFiles(entryFile, version) };
        }
    }
    const fileStem = basename(file, extname(file));
    const preferredNames = [identity?.name, fileStem].filter(Boolean);
    let fn = preferredNames.map(named).find(Boolean);
    if (!fn && deployed.length > 0 && process.stdin.isTTY) {
        console.log(`Which function of ${tenant} is ${basename(file)}?`);
        deployed.forEach((item, index) => console.log(`  ${index + 1}) ${item.name}`));
        const answer = await ask("Function: ");
        fn = named(answer) ?? deployed[Number(answer) - 1];
    }
    if (!fn) fail(`${basename(file)} is not deployed in tenant ${tenant} (deployed: ${deployed.map((item) => item.name).join(", ") || "none"})`);
    return found(fn, file);
}

/** tagline-fn: TAGLINE_FN, or the one built in functions/zig-out. */
export const taglineFn = process.env.TAGLINE_FN || fileURLToPath(new URL("../zig-out/bin/tagline-fn", import.meta.url));

/**
 * Deploy `entryFile`, with the files it imports, as a new version of `fn`
 * with fn's manifest and debug.capture_events on. tagline-fn compiles the
 * files first and prints file:line:column for an error. Returns the
 * function as deployed: {...fn, version, manifest}; null when it failed.
 */
export function deployAgain(fn, entryFile) {
    if (!existsSync(taglineFn)) fail(`${taglineFn} is missing: build it with (cd functions && zig build), or set TAGLINE_FN`);
    const manifest = { ...fn.manifest, debug: { ...fn.manifest?.debug, capture_events: true } };
    const work = mkdtempSync(join(tmpdir(), "tagline-deploy-"));
    try {
        const manifestFile = join(work, "manifest.json");
        writeFileSync(manifestFile, JSON.stringify(manifest));
        const deployed = spawnSync(taglineFn, ["deploy", tenant, fn.name, entryFile, "--manifest", manifestFile, "--url", base], {
            encoding: "utf8",
            env: { ...process.env, TAGLINE_ADMIN_USER: adminUser, TAGLINE_ADMIN_PASS: adminPass },
            stdio: ["ignore", "pipe", "inherit"],
        });
        if (deployed.status !== 0) {
            if (deployed.stdout) console.error(deployed.stdout.trim());
            return null;
        }
        return { ...fn, version: JSON.parse(deployed.stdout).version, manifest };
    } finally {
        rmSync(work, { recursive: true, force: true });
    }
}
