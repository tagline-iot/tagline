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
import { basename } from "node:path";
import { deployAgain, fail, findFunction, readSource, tenant } from "./deployed.mjs";

const { file, hash } = readSource(process.argv[2]);
const { fn, entryFile, same } = await findFunction(file, hash);
if (same) console.log(`${basename(entryFile)} has not changed since ${tenant}/${fn.name}@${fn.version}; deploying it again as a new version.`);
const deployed = deployAgain(fn, entryFile) ?? fail("tagline-fn deploy failed");
console.log(`Deployed ${basename(entryFile)} as ${tenant}/${fn.name}@${deployed.version}, recording its requests. Make a request, then debug it with F5.`);
