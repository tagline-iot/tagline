// Who may import whom in src/, so that the rules stay free of the database and
// the world free of HTML. What an entry point brings together (app.js,
// admin.js, tasks/) is its own business.
import assert from "node:assert/strict";
import { dirname, join, relative } from "node:path";
import { test } from "bun:test";

const SRC = join(import.meta.dir, "../src");
const MAY = {
    rules: ["rules"],
    world: ["rules", "world"],
    views: ["rules", "world", "views"],
    web: ["rules", "world", "web"],
};
// The modules of the runtime that each layer has no business with.
const MAY_NOT = {
    rules: /^tagline:(?!redux$)/,
    world: /^tagline:(html|htmx|http)$/,
    views: /^tagline:(data|workflow|http)$/,
};

const scanner = new Bun.Transpiler({ loader: "js" });
const modules = [...new Bun.Glob("**/*.js").scanSync(SRC)];

test("no layer imports one above it", async () => {
    const wrong = [];
    for (const file of modules) {
        const [layer] = file.split("/");
        if (!MAY[layer]) continue;
        for (const { path } of scanner.scanImports(await Bun.file(join(SRC, file)).text())) {
            const [target] = path.startsWith(".")
                ? relative(SRC, join(SRC, dirname(file), path)).split("/")
                : [path];
            const fine = path.startsWith(".")
                ? MAY[layer].includes(target)
                : !MAY_NOT[layer]?.test(path);
            if (!fine) wrong.push(`${file} imports ${path}`);
        }
    }
    assert.deepEqual(wrong, []);
    assert.ok(modules.length > 60, "the modules were found");
});
