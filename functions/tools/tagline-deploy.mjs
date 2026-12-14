#!/usr/bin/env node
// Deploy a file again as the function it belongs to, recording its requests
// for the debugger (--capture-events):
//
//   node functions/tools/tagline-deploy.mjs <file.js>
//
// The function is found as tagline-debug.mjs finds it (deployed.mjs), so it
// must have been deployed once, with its triggers and grants: the new
// version keeps the current manifest and only turns on debug.capture_events.
// For a file the function imports, its entry file is deployed. tagline-fn
// deploys it, with the local files it imports (ADR-0006 Bundles); build it
// first (cd functions && zig build), or set TAGLINE_FN.
// Environment: see deployed.mjs.
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { fileURLToPath } from "node:url";
import { adminPass, adminUser, base, fail, findFunction, readSource, tenant } from "./deployed.mjs";

const tool = process.env.TAGLINE_FN || fileURLToPath(new URL("../zig-out/bin/tagline-fn", import.meta.url));
if (!existsSync(tool)) fail(`${tool} is missing: build it with (cd functions && zig build), or set TAGLINE_FN`);

const { file, hash } = readSource(process.argv[2]);
const { fn, entryFile, same } = await findFunction(file, hash);
const capturing = fn.manifest?.debug?.capture_events === true;
if (same && capturing) {
    console.log(`${tenant}/${fn.name}@${fn.version} is ${basename(entryFile)} already, and records its requests.`);
    process.exit(0);
}

const manifest = { ...fn.manifest, debug: { ...fn.manifest?.debug, capture_events: true } };
const work = mkdtempSync(join(tmpdir(), "tagline-deploy-"));
try {
    const manifestFile = join(work, "manifest.json");
    writeFileSync(manifestFile, JSON.stringify(manifest));
    const deployed = spawnSync(tool, ["deploy", tenant, fn.name, entryFile, "--manifest", manifestFile, "--url", base], {
        encoding: "utf8",
        env: { ...process.env, TAGLINE_ADMIN_USER: adminUser, TAGLINE_ADMIN_PASS: adminPass },
        stdio: ["ignore", "pipe", "inherit"],
    });
    if (deployed.status !== 0) fail(`tagline-fn deploy failed${deployed.stdout ? `: ${deployed.stdout.trim()}` : ""}`);
    const version = JSON.parse(deployed.stdout).version;
    console.log(`Deployed ${basename(entryFile)} as ${tenant}/${fn.name}@${version}, recording its requests. Make a request, then debug it with F5.`);
} finally {
    rmSync(work, { recursive: true, force: true });
}
