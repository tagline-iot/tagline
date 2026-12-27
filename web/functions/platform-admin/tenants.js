import { Router } from "tagline:http";
import { html, hx } from "tagline:html";
import { htmx } from "tagline:htmx";
import {
    AdminClient,
    AdminConflictError,
    AdminInvalidError,
    AdminNotFoundError,
    AdminOverloadedError,
    AdminResourceInUseError,
    AdminTransportError,
    AdminUnavailableError,
} from "tagline:lns-admin";
import { randomBytes } from "tagline:crypto";
import { renderPage } from "./shared/layout.js";
const app = new Router();
const admin = new AdminClient();
app.use(htmx());

async function allPages(fetchPage, key) {
    const values = [];
    let cursor = null;
    do {
        const page = await fetchPage({ cursor, limit: 100 });
        values.push(...(page[key] || []));
        cursor = page.next_cursor ?? null;
    } while (cursor);
    return values;
}

async function loadTenantData(tenantId) {
    if (!tenantId) return { tenants: [], gateways: [], devices: [], profiles: [] };
    const [gateways, devices, profiles] = await Promise.all([
        allPages((page) => admin.listGateways(tenantId, page), "gateways"),
        allPages((page) => admin.listDevices(tenantId, page), "devices"),
        allPages((page) => admin.listDeviceProfiles(tenantId, page), "device_profiles"),
    ]);
    return { tenants: [], gateways, devices, profiles };
}

function tenantList(req, tenants, selected) {
    return html`<section class="panel">
        <div class="panel-heading">
            <h3>Tenants</h3>
            <span class="count">${tenants.length}</span>
        </div>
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
                                  <form
                                      ${hx({ post: req.url(`/tenants/${tenant.id}/delete`), target: "#main-content", confirm: `Remove tenant ${tenant.id}?` })}
                                  >
                                      <button class="button-danger button-small" type="submit">
                                          Remove
                                      </button>
                                  </form>
                              </div>`,
                      )
                    : html`<p class="empty">No tenants found.</p>`
            }
        </div>
    </section>`;
}

function createTenantForm(req) {
    return html`<section class="panel tenant-create-panel">
        <h3>Add tenant</h3>
        <form class="admin-form" ${hx({ post: req.url("/tenants"), target: "#main-content" })}>
            <label
                >Tenant ID<input
                    name="tenant_id"
                    required
                    pattern="[a-z0-9][a-z0-9-]{0,54}"
                    maxlength="55"
                    placeholder="acme"
            /></label>
            <label
                >Tenant name<input name="name" required maxlength="128" placeholder="Acme"
            /></label>
            <label
                >NetID (6 hex digits)<input
                    name="net_id"
                    required
                    pattern="[0-9a-fA-F]{6}"
                    value="000000"
            /></label>
            <label
                >First gateway EUI<input
                    name="gateway_eui"
                    required
                    pattern="[0-9a-fA-F]{16}"
                    placeholder="A84041FFFFFF0001"
            /></label>
            <label
                >First gateway name<input name="gateway_name" required placeholder="Acme gateway"
            /></label>
            <label
                >Gateway latitude<input
                    name="latitude"
                    type="number"
                    step="any"
                    placeholder="54.6872"
            /></label>
            <label
                >Gateway longitude<input
                    name="longitude"
                    type="number"
                    step="any"
                    placeholder="25.2797"
            /></label>
            <label>Gateway altitude (m)<input name="altitude_m" type="number" step="any" /></label>
            <button type="submit">Create tenant</button>
        </form>
        <p class="muted">
            Creates the default EU868 network, application, Class A OTAA profile, and first Semtech
            UDP gateway.
        </p>
    </section>`;
}

// Gateways send a keepalive every 5 to 30 seconds and the LNS stores what it
// saw every 10 seconds.
const gatewayOnlineMs = 60_000;

function elapsed(ms) {
    const seconds = Math.max(0, Math.round(ms / 1000));
    if (seconds < 60) return `${seconds} s ago`;
    if (seconds < 3600) return `${Math.floor(seconds / 60)} min ago`;
    if (seconds < 86400) return `${Math.floor(seconds / 3600)} h ago`;
    return `${Math.floor(seconds / 86400)} d ago`;
}

function gatewayConnection(gateway) {
    if (gateway.transport === "BASIC_STATION")
        return "Connection status is not recorded for Basic Station";
    const lastSeen = gateway.status?.last_seen_at;
    if (lastSeen == null) return "Not seen yet";
    const age = Date.now() - lastSeen;
    const utc = `${new Date(lastSeen).toISOString().slice(0, 19).replace("T", " ")} UTC`;
    return `${age <= gatewayOnlineMs ? "Online" : "Offline"} · last seen ${elapsed(age)} (${utc})`;
}

function gatewayBox(req, tenantId, gateways) {
    return html`<section class="inventory-box">
        <h3>Gateways · ${gateways.length}</h3>
        ${
            gateways.length
                ? gateways.map(
                      (gateway) =>
                          html`<div class="inventory-item resource-item">
                              <div>
                                  <strong>${gateway.name}</strong><br /><code
                                      >${gateway.gateway_eui}</code
                                  >
                                  <small
                                      >${gateway.latitude == null ? "Location not set" : `${gateway.latitude}, ${gateway.longitude}${gateway.altitude_m == null ? "" : ` · ${gateway.altitude_m} m`}`}</small
                                  ><br />
                                  <small>${gatewayConnection(gateway)}</small>
                              </div>
                              <form
                                  class="gateway-location-form"
                                  ${hx({ post: req.url(`/tenants/${tenantId}/gateways/${gateway.gateway_eui}/location`), target: "#main-content" })}
                              >
                                  <input
                                      name="latitude"
                                      type="number"
                                      step="any"
                                      value="${gateway.latitude ?? ""}"
                                      placeholder="Latitude"
                                      aria-label="Latitude"
                                  />
                                  <input
                                      name="longitude"
                                      type="number"
                                      step="any"
                                      value="${gateway.longitude ?? ""}"
                                      placeholder="Longitude"
                                      aria-label="Longitude"
                                  />
                                  <input
                                      name="altitude_m"
                                      type="number"
                                      step="any"
                                      value="${gateway.altitude_m ?? ""}"
                                      placeholder="Altitude m"
                                      aria-label="Altitude in metres"
                                  />
                                  <button class="button-secondary button-small">
                                      Save location
                                  </button>
                              </form>
                              <form
                                  ${hx({ post: req.url(`/tenants/${tenantId}/gateways/${gateway.gateway_eui}/delete`), target: "#main-content", confirm: `Remove gateway ${gateway.gateway_eui}?` })}
                              >
                                  <button class="button-danger button-small">Remove</button>
                              </form>
                          </div>`,
                  )
                : html`<p class="empty">No gateways registered.</p>`
        }
        <h4>Add gateway</h4>
        <form
            class="admin-form resource-form"
            ${hx({ post: req.url(`/tenants/${tenantId}/gateways`), target: "#main-content" })}
        >
            <label
                >Gateway EUI<input name="gateway_eui" required pattern="[0-9a-fA-F]{16}"
            /></label>
            <label>Name<input name="name" required /></label>
            <label
                >Transport<select name="transport">
                    <option value="SEMTECH_UDP">Semtech UDP</option>
                    <option value="BASIC_STATION">Basic Station</option>
                </select></label
            >
            <label
                >Latitude<input name="latitude" type="number" step="any" placeholder="54.6872"
            /></label>
            <label
                >Longitude<input name="longitude" type="number" step="any" placeholder="25.2797"
            /></label>
            <label>Altitude (m)<input name="altitude_m" type="number" step="any" /></label>
            <button type="submit">Add gateway</button>
        </form>
        <form
            class="transport-control"
            ${hx({ post: req.url(`/tenants/${tenantId}/transport`), target: "#main-content" })}
        >
            <p>
                Current transport:
                ${gateways.length && gateways.every((gateway) => gateway.transport === "BASIC_STATION") ? "Basic Station" : "Semtech UDP"}
            </p>
            <button
                class="button-secondary"
                type="submit"
                name="transport"
                value="${gateways.length && gateways.every((gateway) => gateway.transport === "BASIC_STATION") ? "SEMTECH_UDP" : "BASIC_STATION"}"
                ${gateways.length ? "" : " disabled"}
            >
                Switch all gateways
            </button>
            <small
                >Basic Station requires the LNS Station listener, TLS, and gateway
                credentials.</small
            >
        </form>
    </section>`;
}

function deviceBox(req, tenantId, devices, profiles) {
    return html`<section class="inventory-box">
        <h3>Devices · ${devices.length}</h3>
        ${
            devices.length
                ? devices.map(
                      (device) =>
                          html`<div class="inventory-item resource-item">
                              <span
                                  ><strong>${device.name}</strong><br /><code
                                      >${device.dev_eui}</code
                                  ></span
                              >
                              <form
                                  ${hx({ post: req.url(`/tenants/${tenantId}/devices/${device.dev_eui}/delete`), target: "#main-content", confirm: `Remove device ${device.dev_eui}?` })}
                              >
                                  <button class="button-danger button-small">Remove</button>
                              </form>
                          </div>`,
                  )
                : html`<p class="empty">No devices registered.</p>`
        }
        <h4>Add OTAA device</h4>
        <form
            class="admin-form resource-form"
            ${hx({ post: req.url(`/tenants/${tenantId}/devices`), target: "#main-content" })}
        >
            <label>DevEUI<input name="dev_eui" required pattern="[0-9a-fA-F]{16}" /></label>
            <label>JoinEUI<input name="join_eui" required pattern="[0-9a-fA-F]{16}" /></label>
            <label>Name<input name="name" required /></label>
            <label
                >AppKey<input
                    name="app_key"
                    type="password"
                    required
                    pattern="[0-9a-fA-F]{32}"
                    autocomplete="new-password"
            /></label>
            <label
                >Device profile<select name="device_profile_id" required>
                    ${profiles.map((profile) => html`<option value="${profile.id}">${profile.name} (${profile.region}, Class ${profile.device_class}, ${profile.activation_mode})</option>`)}
                </select></label
            >
            <button type="submit" ${profiles.length ? "" : " disabled"}>Add device</button>
        </form>
    </section>`;
}

async function page(req, res, selected = "", message = "", isError = false) {
    let tenants = [];
    let inventory = await loadTenantData("");
    const requestedTenantId = typeof selected === "string" ? selected : "";
    let selectedTenant;
    try {
        tenants = await allPages((params) => admin.listLnsTenants(params), "tenants");
        const found = tenants.find((tenant) => tenant.id === requestedTenantId);
        inventory = await loadTenantData(found?.id);
        selectedTenant = found;
    } catch (error) {
        console.error("could not load the tenants:", error?.stack ?? String(error));
        message = [message, describeError(error)].filter(Boolean).join(" ");
        isError = true;
    }
    const selectedTenantId = selectedTenant?.id ?? "";
    const content = html`<div id="platform-console">
        <div class="page-heading">
            <div>
                <p class="eyebrow">LNS PLATFORM</p>
                <h2>Tenant management</h2>
                <p class="muted">
                    Manage tenants, gateways, devices, and gateway locations. New tenants use EU868
                    with an OTAA Class A profile.
                </p>
            </div>
            <button
                class="button-secondary"
                ${hx({ get: req.url(selectedTenantId ? `/${selectedTenantId}` : "/"), target: "#main-content" })}
            >
                Refresh
            </button>
        </div>
        ${message ? html`<div class="notice${isError ? " notice-error" : ""}" role="status">${message}</div>` : ""}
        ${createTenantForm(req)}
        <div class="panel-grid tenant-layout grid grid-cols-1 gap-4 xl:grid-cols-2">
            ${tenantList(req, tenants, selectedTenantId)}
            <section class="panel">
                <div class="panel-heading">
                    <h3>${selectedTenant?.name ?? "Select a tenant"}</h3>
                </div>
                ${selectedTenantId ? html`<div class="inventory">${gatewayBox(req, selectedTenantId, inventory.gateways)}${deviceBox(req, selectedTenantId, inventory.devices, inventory.profiles)}</div>` : html`<p class="empty">Choose a tenant to view its gateways and devices.</p>`}
            </section>
        </div>
    </div>`;
    return renderPage(req, res, {
        title: selectedTenant?.name ?? "Tenants",
        activeId: "tenants",
        content,
    });
}

function formValues(req) {
    return Object.fromEntries(
        Object.entries(req.body || {}).map(([key, value]) => [key, String(value ?? "").trim()]),
    );
}

function operationId() {
    return Array.from(randomBytes(16), (value) => value.toString(16).padStart(2, "0")).join("");
}

const resourceNames = {
    api_key: "API key",
    dead_letter: "undelivered message",
    join_accept_handoff: "join in progress",
    network_policy: "network",
};

function resourceName(resource) {
    return resourceNames[resource] ?? resource.replaceAll("_", " ");
}

const conflicts = {
    already_exists: "The ID, name, or EUI is already in use.",
    idempotency_key_reused: "This request was already sent with different values. Try again.",
    revision_mismatch: "Someone else changed this in the meantime. Try again.",
};

function describeError(error) {
    if (error instanceof AdminConflictError)
        return conflicts[error.reason] ?? `The change is not possible: ${error.reason}.`;
    if (error instanceof AdminInvalidError)
        return `The value of ${error.field.split(".").pop().replaceAll("_", " ")} is not valid (${error.reason.replaceAll("_", " ")}).`;
    if (error instanceof AdminNotFoundError)
        return `The ${resourceName(error.resource)} ${error.id} does not exist.`;
    if (error instanceof AdminResourceInUseError)
        return `Still in use by: ${error.dependents.map(({ resource, id }) => `${resourceName(resource)} ${id}`).join(", ")}.`;
    if (error instanceof AdminOverloadedError) return "The LNS is busy. Try again in a moment.";
    if (error instanceof AdminUnavailableError || error instanceof AdminTransportError)
        return "The LNS is not available right now. Try again in a moment.";
    return error.message;
}

// What removing a tenant deletes first. Anything else that blocks its removal
// cannot be deleted here.
const removable = new Set([
    "application",
    "area",
    "device",
    "device_group",
    "device_profile",
    "gateway",
    "network_policy",
]);

function removalBlocked(tenantId, blockers) {
    const kinds = blockers.map(({ resource }) => resource);
    const unchanged = `Tenant ${tenantId} was not removed, and nothing in it was deleted.`;
    if (kinds.every((kind) => kind === "command_result"))
        return new Error(
            `${unchanged} The LNS keeps a record of everything added for 24 hours. Try again 24 hours after the last tenant, gateway, or device was added.`,
        );
    const reasons = [];
    const accounts = kinds.filter((kind) => kind === "user" || kind === "api_key");
    if (accounts.length)
        reasons.push(`it still has a${accounts.includes("user") ? " user" : "n API key"}`);
    if (kinds.some((kind) => !accounts.includes(kind) && kind !== "command_result"))
        reasons.push("the LNS keeps its device sessions, traffic, or payload schemas");
    return new Error(`${unchanged} It cannot be removed here because ${reasons.join(", and ")}.`);
}

async function action(req, res, tenant, success, callback) {
    try {
        await callback();
        return page(req, res, tenant, success);
    } catch (error) {
        return page(req, res, tenant, describeError(error), true);
    }
}

app.get("/", (req, res) => page(req, res));
app.get("/:tenant", (req, res) => page(req, res, req.params.tenant));

app.post("/tenants", async (req, res) => {
    const input = formValues(req);
    return action(req, res, input.tenant_id, `Tenant ${input.tenant_id} created.`, async () => {
        await admin.createLnsTenant({
            tenantId: input.tenant_id,
            name: input.name,
            gatewayEui: input.gateway_eui.toLowerCase(),
            gatewayName: input.gateway_name,
            netId: input.net_id.toLowerCase(),
            operationId: operationId(),
        });
        if (input.latitude !== "" || input.longitude !== "" || input.altitude_m !== "") {
            const gateway = await admin.getGateway(
                input.tenant_id,
                input.gateway_eui.toLowerCase(),
            );
            const numberOrNull = (value) => (value === "" ? null : Number(value));
            await admin.updateGateway(
                input.tenant_id,
                input.gateway_eui.toLowerCase(),
                gateway.revision,
                {
                    area_id: gateway.area_id,
                    name: gateway.name,
                    description: gateway.description,
                    transport: gateway.transport,
                    tx_rf_chain: gateway.tx_rf_chain,
                    antenna_gain_db: gateway.antenna_gain_db,
                    latitude: numberOrNull(input.latitude),
                    longitude: numberOrNull(input.longitude),
                    altitude_m: numberOrNull(input.altitude_m),
                    enabled: gateway.enabled,
                    beacon_enabled: gateway.beacon_enabled,
                    class_b_downlink: gateway.class_b_downlink,
                },
            );
        }
    });
});

app.post("/tenants/:tenant/delete", async (req, res) => {
    const tenantId = req.params.tenant;
    return action(req, res, "", `Tenant ${tenantId} removed.`, async () => {
        // The LNS refuses to delete a tenant that is in use and changes
        // nothing. Ask first, so that a tenant that has to stay keeps its
        // gateways and devices.
        try {
            return await admin.deleteLnsTenant(tenantId);
        } catch (error) {
            if (!(error instanceof AdminResourceInUseError)) throw error;
            const blockers = error.dependents.filter(({ resource }) => !removable.has(resource));
            if (blockers.length) throw removalBlocked(tenantId, blockers);
        }
        const [devices, gateways, profiles, groups, applications, areas, policies] =
            await Promise.all([
                allPages((page) => admin.listDevices(tenantId, page), "devices"),
                allPages((page) => admin.listGateways(tenantId, page), "gateways"),
                allPages((page) => admin.listDeviceProfiles(tenantId, page), "device_profiles"),
                allPages((page) => admin.listDeviceGroups(tenantId, page), "device_groups"),
                allPages((page) => admin.listApplications(tenantId, page), "applications"),
                allPages((page) => admin.listAreas(tenantId, page), "areas"),
                allPages((page) => admin.listNetworkPolicies(tenantId, page), "network_policies"),
            ]);
        for (const device of devices) await admin.deleteDevice(tenantId, device.dev_eui);
        for (const gateway of gateways) await admin.deleteGateway(tenantId, gateway.gateway_eui);
        for (const profile of profiles) await admin.deleteDeviceProfile(tenantId, profile.id);
        for (const group of groups) await admin.deleteDeviceGroup(tenantId, group.id);
        for (const application of applications)
            await admin.deleteApplication(tenantId, application.id);
        for (const area of areas) await admin.deleteArea(tenantId, area.id);
        for (const policy of policies) await admin.deleteNetworkPolicy(tenantId, policy.id);
        await admin.deleteLnsTenant(tenantId);
    });
});

app.post("/tenants/:tenant/gateways", async (req, res) => {
    const input = formValues(req);
    const numberOrNull = (value) => (value === "" ? null : Number(value));
    return action(req, res, req.params.tenant, `Gateway ${input.gateway_eui} created.`, () =>
        admin.createGateway(
            req.params.tenant,
            {
                gateway_eui: input.gateway_eui.toLowerCase(),
                name: input.name,
                transport: input.transport,
                tx_rf_chain: 0,
                antenna_gain_db: 0,
                latitude: numberOrNull(input.latitude),
                longitude: numberOrNull(input.longitude),
                altitude_m: numberOrNull(input.altitude_m),
                enabled: true,
            },
            operationId(),
        ),
    );
});

app.post("/tenants/:tenant/transport", async (req, res) => {
    const target = formValues(req).transport;
    return action(req, res, req.params.tenant, `Gateway transport set to ${target}.`, async () => {
        const gateways = await allPages(
            (params) => admin.listGateways(req.params.tenant, params),
            "gateways",
        );
        await Promise.all(
            gateways.map((gateway) =>
                admin.updateGateway(req.params.tenant, gateway.gateway_eui, gateway.revision, {
                    area_id: gateway.area_id,
                    name: gateway.name,
                    description: gateway.description,
                    transport: target,
                    tx_rf_chain: gateway.tx_rf_chain,
                    antenna_gain_db: gateway.antenna_gain_db,
                    latitude: gateway.latitude,
                    longitude: gateway.longitude,
                    altitude_m: gateway.altitude_m,
                    enabled: gateway.enabled,
                    beacon_enabled: gateway.beacon_enabled,
                    class_b_downlink: gateway.class_b_downlink,
                }),
            ),
        );
    });
});

app.post("/tenants/:tenant/gateways/:eui/location", async (req, res) => {
    const input = formValues(req);
    const numberOrNull = (value) => (value === "" ? null : Number(value));
    return action(
        req,
        res,
        req.params.tenant,
        `Location for gateway ${req.params.eui} updated.`,
        async () => {
            const gateway = await admin.getGateway(req.params.tenant, req.params.eui);
            await admin.updateGateway(req.params.tenant, req.params.eui, gateway.revision, {
                area_id: gateway.area_id,
                name: gateway.name,
                description: gateway.description,
                transport: gateway.transport,
                tx_rf_chain: gateway.tx_rf_chain,
                antenna_gain_db: gateway.antenna_gain_db,
                latitude: numberOrNull(input.latitude),
                longitude: numberOrNull(input.longitude),
                altitude_m: numberOrNull(input.altitude_m),
                enabled: gateway.enabled,
                beacon_enabled: gateway.beacon_enabled,
                class_b_downlink: gateway.class_b_downlink,
            });
        },
    );
});

app.post("/tenants/:tenant/gateways/:eui/delete", async (req, res) => {
    return action(req, res, req.params.tenant, `Gateway ${req.params.eui} removed.`, () =>
        admin.deleteGateway(req.params.tenant, req.params.eui),
    );
});

app.post("/tenants/:tenant/devices", async (req, res) => {
    const input = formValues(req);
    let appKey = input.app_key.toLowerCase();
    input.app_key = "";
    if (req.body) req.body.app_key = "";
    try {
        return await action(req, res, req.params.tenant, `Device ${input.dev_eui} created.`, () =>
            admin.createDevice(
                req.params.tenant,
                {
                    dev_eui: input.dev_eui.toLowerCase(),
                    join_eui: input.join_eui.toLowerCase(),
                    device_profile_id: input.device_profile_id,
                    name: input.name,
                    app_key_hex: appKey,
                    enabled: true,
                },
                operationId(),
            ),
        );
    } finally {
        appKey = "";
    }
});

app.post("/tenants/:tenant/devices/:eui/delete", async (req, res) => {
    return action(req, res, req.params.tenant, `Device ${req.params.eui} removed.`, () =>
        admin.deleteDevice(req.params.tenant, req.params.eui),
    );
});

export const handler = app.handler();
