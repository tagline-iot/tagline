import { randomBytes } from "./random.js";
import { rpc as hostRpc } from "./admin-rpc.js";
import { valueList } from "./payload.js";

/** The enums of the admin API, by name: `enums.Intent`. */
export { enums } from "./admin-contract.js";

const SERVICE = "OrchestratorService";
const WAIT_READY_CAP_MS = 60_000;
const STATION_API = [1, 1];

export class AdminError extends Error {
    constructor(message, requestId = null) {
        super(message);
        this.name = new.target.name;
        this.requestId = requestId;
    }
}
export class AdminAuthenticationError extends AdminError {}
export class AdminPermissionDeniedError extends AdminError {
    constructor(scope, requestId) {
        super(`permission denied: requires scope ${scope}`, requestId);
        this.requiredScope = scope;
    }
}
export class AdminInvalidError extends AdminError {
    constructor(field, reason, requestId) {
        super(`invalid argument ${field}: ${reason}`, requestId);
        this.field = field;
        this.reason = reason;
    }
}
export class AdminConflictError extends AdminError {
    constructor(reason, requestId) {
        super(`conflict: ${reason}`, requestId);
        this.reason = reason;
    }
}
export class StaleGenerationError extends AdminError {
    constructor(currentGeneration, requestId) {
        super("tenant generation is stale", requestId);
        this.currentGeneration = currentGeneration;
    }
}
export class AdminNotFoundError extends AdminError {
    constructor(resource, id, requestId) {
        super(`${resource} not found: ${id}`, requestId);
        this.resource = resource;
        this.id = id;
        this.tenantId = resource === "tenant" ? id : null;
    }
}
/** `dependents` holds some of the blocking resources, as `{ resource, id }`. */
export class AdminResourceInUseError extends AdminError {
    constructor(dependents, requestId) {
        super(
            `in use by: ${dependents.map(({ resource, id }) => `${resource} ${id}`).join(", ")}`,
            requestId,
        );
        this.dependents = Object.freeze([...dependents]);
    }
}
export class AdminUnavailableError extends AdminError {
    constructor(reason, requestId) {
        super(`service unavailable: ${reason}`, requestId);
        this.reason = reason;
    }
}
export class AdminOverloadedError extends AdminError {
    constructor(retryAfterMs, requestId) {
        super("admin service overloaded", requestId);
        this.retryAfterMs = retryAfterMs;
    }
}
export class UnsupportedByReconcilerError extends AdminError {}
export class AdminTransportError extends AdminError {}

/** A tenant key secret is returned once and omitted from inspection and JSON. */
export class IssuedTenantKey {
    #secret;
    constructor({ tenant_id, key_id, secret }) {
        this.tenantId = tenant_id;
        this.keyId = key_id;
        this.#secret = secret;
        Object.freeze(this);
    }
    get secret() {
        return this.#secret;
    }
    toString() {
        return `IssuedTenantKey(tenantId=${this.tenantId}, keyId=${this.keyId}, secret=<redacted>)`;
    }
    toJSON() {
        return { tenantId: this.tenantId, keyId: this.keyId, secret: "<redacted>" };
    }
}

/** An admin key secret is returned once and omitted from inspection and JSON. */
export class CreatedAdminKey {
    #secret;
    constructor({ key, secret }) {
        this.key = key;
        this.#secret = secret;
        Object.freeze(this);
    }
    get secret() {
        return this.#secret;
    }
    toString() {
        return `CreatedAdminKey(keyId=${this.key?.key_id ?? "<unknown>"}, secret=<redacted>)`;
    }
    toJSON() {
        return { key: this.key, secret: "<redacted>" };
    }
}

function mapAdminError(error, requestId) {
    switch (error?.kind) {
        case "unauthenticated":
            return new AdminAuthenticationError("admin authentication failed", requestId);
        case "permission_denied":
            return new AdminPermissionDeniedError(error.required_scope, requestId);
        case "invalid":
            return new AdminInvalidError(error.field, error.reason, requestId);
        case "conflict":
            return new AdminConflictError(error.reason, requestId);
        case "stale_generation":
            return new StaleGenerationError(error.current_generation, requestId);
        case "not_found":
            return new AdminNotFoundError(
                error.resource ?? "tenant",
                error.id ?? error.tenant_id,
                requestId,
            );
        case "resource_in_use":
            return new AdminResourceInUseError(error.dependents ?? [], requestId);
        case "unavailable":
            return new AdminUnavailableError(error.reason, requestId);
        case "overloaded":
            return new AdminOverloadedError(error.retry_after_ms ?? 0, requestId);
        case "unknown_method":
            return new UnsupportedByReconcilerError("unsupported by this reconciler", requestId);
        case "transport":
            return new AdminTransportError("admin transport failure", requestId);
        case "application":
            return new AdminError("admin protocol error", requestId);
        default:
            return new AdminTransportError(
                `admin RPC call failed: ${error?.message ?? error}`,
                requestId,
            );
    }
}

function makeRequestId() {
    return Array.from(randomBytes(16), (n) => n.toString(16).padStart(2, "0")).join("");
}

function requestContext(apiKey) {
    return { api_key: apiKey };
}

/**
 * Client for the private tenant orchestrator API. The host supplies `rpc.call`
 * and owns socket setup, TLS verification, framing, and the Thrift codec.
 */
export class AdminClient {
    #rpc;
    #apiKey;
    #timeoutMs;

    constructor({ rpc = hostRpc, apiKey = hostRpc && "host-managed", timeoutMs = 10_000 } = {}) {
        if (!rpc || typeof rpc.call !== "function")
            throw new TypeError("rpc.call(service, method, args) is required");
        if (typeof apiKey !== "string" || apiKey.length === 0)
            throw new TypeError("apiKey must be a non-empty string");
        if (!Number.isInteger(timeoutMs) || timeoutMs <= 0)
            throw new TypeError("timeoutMs must be a positive integer");
        this.#rpc = rpc;
        this.#apiKey = apiKey;
        this.#timeoutMs = timeoutMs;
    }

    toString() {
        return "AdminClient(apiKey=<redacted>)";
    }

    async #invoke(method, args = {}, timeoutMs = this.#timeoutMs) {
        const requestId = makeRequestId();
        try {
            return await this.#rpc.call(
                SERVICE,
                method,
                { ctx: requestContext(this.#apiKey), ...args },
                { timeoutMs },
            );
        } catch (error) {
            throw mapAdminError(error, requestId);
        }
    }

    async #invokeLns(tenantId, service, method, args = {}, idempotencyKey = null) {
        const requestId = makeRequestId();
        try {
            return await this.#rpc.call(
                "LnsAdminService",
                `${service}.${method}`,
                {
                    ctx: requestContext(this.#apiKey),
                    tenant_id: tenantId,
                    idempotency_key: idempotencyKey,
                    args,
                },
                { timeoutMs: this.#timeoutMs },
            );
        } catch (error) {
            throw mapAdminError(error, requestId);
        }
    }

    listLnsTenants({ cursor = "", limit = 100 } = {}) {
        if (!Number.isInteger(limit) || limit < 1 || limit > 100)
            throw new TypeError("limit must be an integer in 1..100");
        return this.#invokeLns(null, "TenantService", "listTenants", { page: { cursor, limit } });
    }
    /**
     * Create a tenant with its default network, application, device profile and
     * first gateway directly in the host's LNS. `bootstrapLnsTenant` does this
     * through the orchestrator instead.
     */
    createLnsTenant(request) {
        return this.#invokeLns(
            null,
            "TenantService",
            "bootstrap",
            {
                request: {
                    id: request.tenantId,
                    name: request.name,
                    gateway_eui: request.gatewayEui,
                    gateway_name: request.gatewayName,
                    net_id: request.netId,
                },
            },
            request.operationId,
        );
    }
    deleteLnsTenant(tenantId) {
        return this.#invokeLns(null, "TenantService", "deleteTenant", { tenant_id: tenantId });
    }
    listGateways(tenantId, { cursor = null, limit = 100 } = {}) {
        return this.#invokeLns(tenantId, "GatewayService", "listGateways", {
            page: { cursor, limit },
        });
    }
    getGateway(tenantId, gatewayEui) {
        return this.#invokeLns(tenantId, "GatewayService", "getGateway", {
            gateway_eui: gatewayEui,
        });
    }
    createGateway(tenantId, gateway, operationId) {
        return this.#invokeLns(
            tenantId,
            "GatewayService",
            "createGateway",
            { gateway },
            operationId,
        );
    }
    updateGateway(tenantId, gatewayEui, expectedRevision, gateway) {
        return this.#invokeLns(tenantId, "GatewayService", "updateGateway", {
            gateway_eui: gatewayEui,
            expected_revision: expectedRevision,
            gateway,
        });
    }
    deleteGateway(tenantId, gatewayEui) {
        return this.#invokeLns(tenantId, "GatewayService", "deleteGateway", {
            gateway_eui: gatewayEui,
        });
    }
    listAreas(tenantId, { cursor = null, limit = 100 } = {}) {
        return this.#invokeLns(tenantId, "AreaService", "listAreas", { page: { cursor, limit } });
    }
    deleteArea(tenantId, areaId) {
        return this.#invokeLns(tenantId, "AreaService", "deleteArea", { area_id: areaId });
    }
    listNetworkPolicies(tenantId, { cursor = null, limit = 100 } = {}) {
        return this.#invokeLns(tenantId, "NetworkPolicyService", "listNetworkPolicies", {
            page: { cursor, limit },
        });
    }
    deleteNetworkPolicy(tenantId, policyId) {
        return this.#invokeLns(tenantId, "NetworkPolicyService", "deleteNetworkPolicy", {
            network_policy_id: policyId,
        });
    }
    listDevices(tenantId, { cursor = null, limit = 100 } = {}) {
        return this.#invokeLns(tenantId, "DeviceService", "listDevices", {
            page: { cursor, limit },
        });
    }
    listDeviceProfiles(tenantId, { cursor = null, limit = 100 } = {}) {
        return this.#invokeLns(tenantId, "DeviceProfileService", "listDeviceProfiles", {
            page: { cursor, limit },
        });
    }
    deleteDeviceProfile(tenantId, profileId) {
        return this.#invokeLns(tenantId, "DeviceProfileService", "deleteDeviceProfile", {
            device_profile_id: profileId,
        });
    }
    listDeviceGroups(tenantId, { cursor = null, limit = 100 } = {}) {
        return this.#invokeLns(tenantId, "DeviceGroupService", "listDeviceGroups", {
            page: { cursor, limit },
        });
    }
    deleteDeviceGroup(tenantId, groupId) {
        return this.#invokeLns(tenantId, "DeviceGroupService", "deleteDeviceGroup", {
            device_group_id: groupId,
        });
    }
    listApplications(tenantId, { cursor = null, limit = 100 } = {}) {
        return this.#invokeLns(tenantId, "ApplicationService", "listApplications", {
            page: { cursor, limit },
        });
    }
    deleteApplication(tenantId, applicationId) {
        return this.#invokeLns(tenantId, "ApplicationService", "deleteApplication", {
            application_id: applicationId,
        });
    }
    deleteDevice(tenantId, devEui) {
        return this.#invokeLns(tenantId, "DeviceService", "deleteDevice", { dev_eui: devEui });
    }
    createDevice(tenantId, device, operationId) {
        const appKeyHex = String(device.app_key_hex ?? device.app_key ?? "").toLowerCase();
        if (!/^[0-9a-f]{32}$/.test(appKeyHex))
            throw new TypeError("device AppKey must contain 32 hexadecimal characters");
        const safeDevice = { ...device, app_key_hex: appKeyHex };
        delete safeDevice.app_key;
        return this.#invokeLns(
            tenantId,
            "DeviceService",
            "createDevice",
            { device: safeDevice },
            operationId,
        );
    }

    /** `descriptor` is a wiretype/1 document: an object, or its JSON text. */
    registerPayloadSchema(tenantId, descriptor, operationId) {
        return this.#invokeLns(
            tenantId,
            "PayloadSchemaService",
            "registerSchema",
            {
                descriptor:
                    typeof descriptor === "string" ? descriptor : JSON.stringify(descriptor),
            },
            operationId,
        );
    }
    getPayloadSchema(tenantId, schemaId, version) {
        return this.#invokeLns(tenantId, "PayloadSchemaService", "getSchema", {
            schema_id: schemaId,
            version,
        });
    }
    listPayloadSchemas(tenantId, { cursor = null, limit = 100 } = {}) {
        return this.#invokeLns(tenantId, "PayloadSchemaService", "listSchemas", {
            page: { cursor, limit },
        });
    }
    /** Fails with `AdminResourceInUseError` while a binding, uplink or downlink uses it. */
    deletePayloadSchema(tenantId, schemaId, version) {
        return this.#invokeLns(tenantId, "PayloadSchemaService", "deleteSchema", {
            schema_id: schemaId,
            version,
        });
    }
    /** Create a binding, or replace its schema if `binding.expected_revision` is current. */
    putPayloadBinding(tenantId, binding) {
        return this.#invokeLns(tenantId, "PayloadSchemaService", "putBinding", { binding });
    }
    listPayloadBindings(tenantId, profileId, { cursor = null, limit = 100 } = {}) {
        return this.#invokeLns(tenantId, "PayloadSchemaService", "listBindings", {
            device_profile_id: profileId,
            page: { cursor, limit },
        });
    }
    deletePayloadBinding(tenantId, key, expectedRevision) {
        return this.#invokeLns(tenantId, "PayloadSchemaService", "deleteBinding", {
            key,
            expected_revision: expectedRevision,
        });
    }

    /** The newest uplinks first, each with its decoded payload. */
    listUplinks(tenantId, { cursor = null, limit = 100 } = {}) {
        return this.#invokeLns(tenantId, "UplinkService", "listUplinks", {
            page: { cursor, limit },
        });
    }
    /**
     * Queue a downlink encoded with the schema bound to its port.
     * `downlink.values` is an object of fields, or the API's list of values.
     */
    enqueueTypedDownlink(tenantId, downlink, operationId) {
        return this.#invokeLns(
            tenantId,
            "DownlinkService",
            "enqueueTypedDownlink",
            {
                downlink: {
                    correlation_id: operationId ?? makeRequestId(),
                    confirmed: false,
                    priority: "NORMAL",
                    ...downlink,
                    values: valueList(downlink.values),
                },
            },
            operationId,
        );
    }

    async submitIntent(intent, { retries = 0 } = {}) {
        if (!Number.isInteger(retries) || retries < 0)
            throw new TypeError("retries must be a non-negative integer");
        const request = {
            tenant_id: intent.tenantId,
            generation: intent.generation,
            intent: intent.intent,
            image_digest: intent.imageDigest,
            memory_mib: intent.memoryMiB,
            cpu_millis: intent.cpuMillis,
            operation_id: intent.operationId,
            ...(intent.station == null ? {} : { station: { mux_eui: intent.station.muxEui } }),
        };
        if (request.station) await this.#requireStationApi();
        for (let attempt = 0; ; attempt++) {
            try {
                return await this.#invoke("submitIntent", { intent: request });
            } catch (error) {
                if (!(error instanceof AdminTransportError) || attempt >= retries) throw error;
                // Resend the exact request and operation ID to let the reconciler deduplicate.
            }
        }
    }

    getStatus(tenantId) {
        return this.#invoke("getStatus", { tenant_id: tenantId });
    }

    waitReady(tenantId, generation, timeoutMs) {
        if (!Number.isInteger(timeoutMs) || timeoutMs <= 0)
            throw new TypeError("timeoutMs must be positive");
        const socketTimeout = Math.max(
            this.#timeoutMs,
            Math.min(timeoutMs, WAIT_READY_CAP_MS) + 5_000,
        );
        return this.#invoke(
            "waitReady",
            { tenant_id: tenantId, generation, timeout_ms: timeoutMs },
            socketTimeout,
        );
    }

    listTenants({ cursor = "", limit = 100 } = {}) {
        if (!Number.isInteger(limit) || limit < 1 || limit > 500)
            throw new TypeError("limit must be an integer in 1..500");
        return this.#invoke("listTenants", { cursor, limit });
    }

    getEndpoints(tenantId) {
        return this.#invoke("getEndpoints", { tenant_id: tenantId });
    }

    async issueTenantKey(request) {
        const issued = await this.#invoke("issueTenantKey", {
            r: {
                tenant_id: request.tenantId,
                name: request.name,
                scopes: [...request.scopes],
                ...(request.expiresAtMs == null ? {} : { expires_at_ms: request.expiresAtMs }),
                operation_id: request.operationId,
            },
        });
        return new IssuedTenantKey(issued);
    }

    revokeTenantKey(tenantId, keyId) {
        return this.#invoke("revokeTenantKey", { tenant_id: tenantId, key_id: keyId });
    }

    bootstrapLnsTenant(request) {
        return this.#invoke("bootstrapLnsTenant", {
            r: {
                tenant_id: request.tenantId,
                name: request.name,
                gateway_eui: request.gatewayEui,
                gateway_name: request.gatewayName,
                net_id: request.netId,
                operation_id: request.operationId,
            },
        });
    }

    async createAdminKey(request) {
        const created = await this.#invoke("createAdminKey", {
            r: { name: request.name, scopes: [...request.scopes] },
        });
        return new CreatedAdminKey(created);
    }

    listAdminKeys() {
        return this.#invoke("listAdminKeys");
    }
    revokeAdminKey(keyId) {
        return this.#invoke("revokeAdminKey", { key_id: keyId });
    }
    getReconcilerInfo() {
        return this.#invoke("getReconcilerInfo");
    }

    async #requireStationApi() {
        const info = await this.getReconcilerInfo();
        const match = /^(\d+)\.(\d+)/.exec(info.admin_api_version ?? "");
        const version = match ? [Number(match[1]), Number(match[2])] : [0, 0];
        if (
            version[0] < STATION_API[0] ||
            (version[0] === STATION_API[0] && version[1] < STATION_API[1])
        ) {
            throw new UnsupportedByReconcilerError(
                "station intents are unsupported by this reconciler",
            );
        }
    }
}
