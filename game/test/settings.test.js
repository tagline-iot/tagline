// The settings of the administrator: what a form may say.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { DEFAULTS, GROUPS, isWithin, readForm, valueOf } from "../src/rules/settings.js";

const FIELDS = GROUPS.flatMap(({ fields }) => fields);
const form = (change = {}) => ({
    ...Object.fromEntries(
        FIELDS.map(({ name, flag }) => {
            const value = valueOf({ ...DEFAULTS, bots: 6 }, name);
            return [name, flag ? (value ? "on" : undefined) : String(value)];
        }),
    ),
    ...change,
});

test("the form holds every setting, and the defaults fit", () => {
    const { values, errors } = readForm(form());
    assert.deepEqual(errors, {});
    assert.deepEqual(values, { ...DEFAULTS, bots: 6 });
});

test("what does not fit is named, and kept as it was typed", () => {
    for (const [name, bad] of [
        ["economySpeed", "0"],
        ["economySpeed", "fast"],
        ["fleetSpeed", ""],
        ["roundMs", "1e99"],
        ["systems", "500"],
        ["systems", "20.5"],
        ["bots", "-1"],
        ["startResources.metal", "1.5"],
    ]) {
        const { values, errors } = readForm(form({ [name]: bad }));
        assert.deepEqual(Object.keys(errors), [name], `${name}=${bad}`);
        assert.equal(valueOf(values, name), bad);
    }
    assert.equal(readForm(form({ economySpeed: "2.5" })).values.economySpeed, 2.5);
    assert.equal(readForm(form({ signup: undefined })).values.signup, false);
    assert.match(readForm(form({ pirates: "30", systems: "20" })).errors.pirates, /more than/);
    assert.ok(Object.keys(readForm().errors).length > 10);
});

test("the edge of the universe", () => {
    const size = { galaxies: 2, systems: 50 };
    assert.ok(isWithin({ galaxy: 2, system: 50 }, size));
    assert.ok(!isWithin({ galaxy: 3, system: 1 }, size));
    assert.ok(!isWithin({ galaxy: 1, system: 51 }, size));
});
