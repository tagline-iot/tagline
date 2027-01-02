// The rules import tagline:redux, which the functions runtime has built in.
// bun gets the same file here (bunfig.toml). Its entity stores need a
// database, which rules do not have: whoever calls one in a unit test fails.
import { plugin } from "bun";

plugin({
    name: "tagline",
    setup(build) {
        build.module("tagline:data", () => ({
            loader: "object",
            exports: { db: undefined, kv: undefined, transaction: undefined },
        }));
        build.module("tagline:redux", async () => ({
            loader: "js",
            contents: await Bun.file(
                new URL("../../../functions/src/js/redux.js", import.meta.url),
            ).text(),
        }));
    },
});
