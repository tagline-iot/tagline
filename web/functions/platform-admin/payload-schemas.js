import { Router } from "tagline:http";
import { html, hx } from "tagline:html";
import { htmx } from "tagline:htmx";
import { payloadBytes } from "tagline:lns/payload";
import { renderPage } from "./shared/layout.js";
import { admin, allPages, describeError, formValues, operationId } from "./shared/lns.js";

const app = new Router();
app.use(htmx());

const shownUplinks = 10;

const example = JSON.stringify(
    {
        format: "wiretype/1",
        id: "tank",
        version: 1,
        byte_order: "big",
        max_length: 2,
        fields: [{ name: "level", type: { kind: "uint", bits: 16 }, scale: "0.1", unit: "m" }],
    },
    null,
    2,
);

const schemaName = ({ schema_id, version }) => `${schema_id} v${version}`;
const time = (ms) => `${new Date(ms).toISOString().slice(0, 19).replace("T", " ")} UTC`;
const hex = (bytes) => Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join(" ");

async function load(tenantId) {
    const [schemas, profiles, recent] = await Promise.all([
        allPages((page) => admin.listPayloadSchemas(tenantId, page), "schemas"),
        allPages((page) => admin.listDeviceProfiles(tenantId, page), "device_profiles"),
        admin.listUplinks(tenantId, { limit: shownUplinks }),
    ]);
    const bindings = await Promise.all(
        profiles.map((profile) =>
            allPages((page) => admin.listPayloadBindings(tenantId, profile.id, page), "bindings"),
        ),
    );
    return { schemas, profiles, bindings: bindings.flat(), uplinks: recent.uplinks };
}

function tenantPanel(req, tenants, selected) {
    return html`<section class="panel">
        <div class="panel-heading"><h3>Tenant</h3></div>
        <div class="tenant-list">
            ${
                tenants.length
                    ? tenants.map(
                          (tenant) =>
                              html`<div
                                  class="tenant-row${tenant.id === selected ? " active" : ""}"
                              >
                                  <a
                                      class="tenant"
                                      ${hx({ get: req.url(`/${tenant.id}`), target: "#main-content", pushUrl: true })}
                                      >${tenant.name} <small>${tenant.id}</small></a
                                  >
                              </div>`,
                      )
                    : html`<p class="empty">No tenants found.</p>`
            }
        </div>
    </section>`;
}

function table(headings, rows, empty) {
    if (!rows.length) return html`<p class="empty">${empty}</p>`;
    return html`<div class="table-scroll">
        <table class="deployments-table">
            <thead>
                <tr>
                    ${headings.map((heading) => html`<th>${heading}</th>`)}
                </tr>
            </thead>
            <tbody>
                ${rows}
            </tbody>
        </table>
    </div>`;
}

function schemaPanel(req, tenantId, schemas, descriptor) {
    const rows = schemas.map(
        ({ ref, descriptor, created_at }) =>
            html`<tr>
                <td><strong>${ref.schema_id}</strong></td>
                <td>${ref.version}</td>
                <td>${time(created_at)}</td>
                <td>
                    <details>
                        <summary>Show</summary>
                        <pre class="schema-descriptor">
${JSON.stringify(JSON.parse(descriptor), null, 2)}</pre>
                    </details>
                </td>
                <td>
                    <form
                        ${hx({ post: req.url(`/tenants/${tenantId}/schemas/delete`), target: "#main-content", confirm: `Delete schema ${schemaName(ref)}?` })}
                    >
                        <input type="hidden" name="schema_id" value="${ref.schema_id}" />
                        <input type="hidden" name="version" value="${ref.version}" />
                        <button class="button-danger button-small">Delete</button>
                    </form>
                </td>
            </tr>`,
    );
    return html`<section class="panel">
        <div class="panel-heading">
            <h3>Schemas</h3>
            <span class="count">${schemas.length}</span>
        </div>
        ${table(["Schema", "Version", "Registered", "Definition", ""], rows, "No schemas registered.")}
        <form
            class="admin-form resource-form schema-form"
            ${hx({ post: req.url(`/tenants/${tenantId}/schemas`), target: "#main-content" })}
        >
            <h4>Register a schema version</h4>
            <label
                >Definition (wiretype/1 JSON)<textarea
                    name="descriptor"
                    rows="10"
                    required
                    spellcheck="false"
                >
${descriptor || example}</textarea>
            </label>
            <button type="submit">Register</button>
        </form>
        <p class="muted">
            A version never changes. To change a schema, register the next version and bind it.
        </p>
    </section>`;
}

function bindingPanel(req, tenantId, { schemas, profiles, bindings }) {
    const names = new Map(profiles.map((profile) => [profile.id, profile.name]));
    const rows = bindings.map(
        (binding) =>
            html`<tr>
                <td>${names.get(binding.device_profile_id)}</td>
                <td>${binding.direction === "UPLINK" ? "Uplink" : "Downlink"}</td>
                <td>${binding.fport}</td>
                <td>${schemaName(binding.schema)}</td>
                <td>
                    <form
                        ${hx({ post: req.url(`/tenants/${tenantId}/bindings/delete`), target: "#main-content", confirm: `Unbind port ${binding.fport} of ${names.get(binding.device_profile_id)}?` })}
                    >
                        <input
                            type="hidden"
                            name="device_profile_id"
                            value="${binding.device_profile_id}"
                        />
                        <input type="hidden" name="direction" value="${binding.direction}" />
                        <input type="hidden" name="fport" value="${binding.fport}" />
                        <input type="hidden" name="revision" value="${binding.revision}" />
                        <button class="button-danger button-small">Unbind</button>
                    </form>
                </td>
            </tr>`,
    );
    const ready = schemas.length && profiles.length;
    return html`<section class="panel">
        <div class="panel-heading">
            <h3>Bindings</h3>
            <span class="count">${bindings.length}</span>
        </div>
        ${table(["Device profile", "Direction", "Port", "Schema", ""], rows, "No ports are bound. Payloads are not decoded.")}
        <form
            class="admin-form resource-form"
            ${hx({ post: req.url(`/tenants/${tenantId}/bindings`), target: "#main-content" })}
        >
            <h4>Bind a port</h4>
            <label
                >Device profile<select name="device_profile_id" required>
                    ${profiles.map((profile) => html`<option value="${profile.id}">${profile.name}</option>`)}
                </select></label
            >
            <label
                >Direction<select name="direction">
                    <option value="UPLINK">Uplink</option>
                    <option value="DOWNLINK">Downlink</option>
                </select></label
            >
            <label>Port<input name="fport" type="number" min="1" max="223" required /></label>
            <label
                >Schema<select name="schema" required>
                    ${schemas.map(({ ref }) => html`<option value="${ref.schema_id}/${ref.version}">${schemaName(ref)}</option>`)}
                </select></label
            >
            <button type="submit" ${ready ? "" : " disabled"}>Bind</button>
        </form>
        <p class="muted">
            Binding a port again replaces its schema. Uplinks keep the schema they arrived with.
        </p>
    </section>`;
}

function decodedValue(value) {
    const raw =
        value.kind === "BYTES"
            ? hex(payloadBytes(value.bytes_value))
            : String(value.integer_value ?? value.boolean_value);
    const text = value.symbol ?? value.normalized_decimal ?? raw;
    return html`<div>${value.path}: <strong>${text}</strong> ${value.unit ?? ""}</div>`;
}

function decoded(uplink) {
    const result = uplink.payload_decode;
    if (!result) return "No application payload";
    if (result.status === "NO_SCHEMA") return "No schema bound";
    const name = html`<small>${schemaName(result.schema)}</small>`;
    if (result.status === "DECODED") return html`${result.values.map(decodedValue)} ${name}`;
    const { code, byte_offset, path } = result.error;
    return html`Not decoded: ${code.replaceAll("_", " ")} at byte
    ${byte_offset}${path ? ` (${path})` : ""} ${name}`;
}

function uplinkPanel(uplinks) {
    const rows = uplinks.map(
        (uplink) =>
            html`<tr>
                <td>${time(uplink.received_at)}</td>
                <td><code>${uplink.dev_eui}</code></td>
                <td>${uplink.fport ?? "–"}</td>
                <td><code>${hex(payloadBytes(uplink.application_payload ?? []))}</code></td>
                <td>${decoded(uplink)}</td>
            </tr>`,
    );
    return html`<section class="panel">
        <div class="panel-heading"><h3>Last uplinks</h3></div>
        ${table(["Received", "Device", "Port", "Payload", "Values"], rows, "No uplinks received yet.")}
    </section>`;
}

async function page(
    req,
    res,
    { tenantId = "", message = "", isError = false, descriptor = "" } = {},
) {
    let tenants = [];
    let selected;
    let data;
    try {
        tenants = await allPages((params) => admin.listLnsTenants(params), "tenants");
        const found = tenants.find((tenant) => tenant.id === tenantId);
        if (found) data = await load(found.id);
        selected = found;
    } catch (error) {
        console.error("could not load the payload schemas:", error?.stack ?? String(error));
        message = [message, describeError(error)].filter(Boolean).join(" ");
        isError = true;
    }
    const content = html`<div class="payload-page">
        <div class="page-heading">
            <div>
                <p class="eyebrow">LNS PLATFORM</p>
                <h2>Payload schemas</h2>
                <p class="muted">
                    A schema describes the bytes of a payload. Bind it to a port of a device profile
                    to decode uplinks, or to send downlinks by field name.
                </p>
            </div>
            <button
                class="button-secondary"
                ${hx({ get: req.url(selected ? `/${selected.id}` : "/"), target: "#main-content" })}
            >
                Refresh
            </button>
        </div>
        ${message ? html`<div class="notice${isError ? " notice-error" : ""}" role="status">${message}</div>` : ""}
        ${tenantPanel(req, tenants, selected?.id)}
        ${
            selected
                ? html`${schemaPanel(req, selected.id, data.schemas, descriptor)}
                  ${bindingPanel(req, selected.id, data)} ${uplinkPanel(data.uplinks)}`
                : ""
        }
    </div>`;
    return renderPage(req, res, {
        title: "Payload schemas",
        activeId: "payload-schemas",
        content,
    });
}

/** Runs `change`, which returns the message of its success. */
async function action(req, res, change, input = {}) {
    const tenantId = req.params.tenant;
    try {
        return page(req, res, { tenantId, message: await change(tenantId) });
    } catch (error) {
        return page(req, res, { ...input, tenantId, message: describeError(error), isError: true });
    }
}

app.get("/", (req, res) => page(req, res));
app.get("/:tenant", (req, res) => page(req, res, { tenantId: req.params.tenant }));

app.post("/tenants/:tenant/schemas", (req, res) => {
    const { descriptor } = formValues(req);
    return action(
        req,
        res,
        async (tenantId) => {
            const { ref } = await admin.registerPayloadSchema(tenantId, descriptor, operationId());
            return `Schema ${schemaName(ref)} is registered.`;
        },
        { descriptor },
    );
});

app.post("/tenants/:tenant/schemas/delete", (req, res) => {
    const input = formValues(req);
    return action(req, res, async (tenantId) => {
        const version = Number(input.version);
        await admin.deletePayloadSchema(tenantId, input.schema_id, version);
        return `Schema ${schemaName({ schema_id: input.schema_id, version })} is deleted.`;
    });
});

const bindingKey = (input) => ({
    device_profile_id: input.device_profile_id,
    direction: input.direction,
    fport: Number(input.fport),
});

app.post("/tenants/:tenant/bindings", (req, res) => {
    const input = formValues(req);
    return action(req, res, async (tenantId) => {
        const key = bindingKey(input);
        const [schema_id, version] = input.schema.split("/");
        const schema = { schema_id, version: Number(version) };
        const bindings = await allPages(
            (params) => admin.listPayloadBindings(tenantId, key.device_profile_id, params),
            "bindings",
        );
        const current = bindings.find(
            ({ direction, fport }) => direction === key.direction && fport === key.fport,
        );
        await admin.putPayloadBinding(tenantId, {
            key,
            schema,
            expected_revision: current?.revision,
        });
        return `Port ${key.fport} now uses ${schemaName(schema)}.`;
    });
});

app.post("/tenants/:tenant/bindings/delete", (req, res) => {
    const input = formValues(req);
    return action(req, res, async (tenantId) => {
        await admin.deletePayloadBinding(tenantId, bindingKey(input), Number(input.revision));
        return `Port ${input.fport} is no longer bound.`;
    });
});

export const handler = app.handler();
