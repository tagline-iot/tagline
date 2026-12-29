import { createRequestContext, newIdempotencyKey } from "./context.js";
import { mapRpcError, OverloadedError, TransportError } from "./errors.js";
import { paginate } from "./pagination.js";
import { services } from "./contract.js";
import { rpc as hostRpc } from "./rpc.js";

/** Client properties whose name is not the plural of the resource. */
const PROPERTY_NAMES = Object.freeze({ PayloadSchemaService: "schemas", SystemService: "system" });

/** The client property of an IDL service: `DeviceGroupService` is `deviceGroups`. */
function propertyName(service) {
    if (PROPERTY_NAMES[service]) return PROPERTY_NAMES[service];
    const resource = service.replace(/Service$/, "");
    return resource[0].toLowerCase() + resource.slice(1).replace(/(?<![aeiou])y$/, "ie") + "s";
}

/** rpc.call(service, method, args) is supplied by the host; it must perform one Thrift RPC. */
export class Client {
    #rpc;
    #apiKey;
    constructor({
        rpc = hostRpc,
        apiKey = hostRpc && "host-managed",
        actingTenantId = null,
        retry = {},
    } = {}) {
        if (!rpc || typeof rpc.call !== "function")
            throw new TypeError("rpc.call(service, method, args) is required");
        if (typeof apiKey !== "string" || !apiKey)
            throw new TypeError("apiKey must be a non-empty string");
        this.#rpc = rpc;
        this.#apiKey = apiKey;
        this.actingTenantId = actingTenantId;
        this.retry = Object.freeze({
            attempts: retry.attempts ?? 4,
            baseDelayMs: retry.baseDelayMs ?? 200,
            maxDelayMs: retry.maxDelayMs ?? 5000,
            sleep: retry.sleep ?? ((ms) => new Promise((resolve) => setTimeout(resolve, ms))),
            random: retry.random ?? Math.random,
        });
        if (!Number.isInteger(this.retry.attempts) || this.retry.attempts < 1)
            throw new TypeError("retry.attempts must be positive");
        for (const service of Object.keys(services))
            this[propertyName(service)] = new Namespace(this, service);
        Object.assign(this.events, {
            poll: (options) => this.pollEvents(options),
            tail: (options) => this.tailEvents(options),
        });
    }
    async call(
        service,
        method,
        args = {},
        { idempotencyKey = null, tenantScoped = true, retryable = false } = {},
    ) {
        const key = retryable ? (idempotencyKey ?? newIdempotencyKey()) : idempotencyKey;
        for (let attempt = 0; ; attempt++) {
            const context = createRequestContext(this.#apiKey, {
                actingTenantId: tenantScoped ? this.actingTenantId : null,
                idempotencyKey: key,
            });
            try {
                return await this.#rpc.call(service, method, { ctx: context, ...args });
            } catch (raw) {
                const error = mapRpcError(raw, context.request_id);
                const retry =
                    retryable &&
                    attempt + 1 < this.retry.attempts &&
                    (error instanceof TransportError || error instanceof OverloadedError);
                if (!retry) throw error;
                const backoff =
                    Math.min(this.retry.maxDelayMs, this.retry.baseDelayMs * 2 ** attempt) *
                    (0.5 + this.retry.random());
                await this.retry.sleep(
                    Math.max(backoff, error instanceof OverloadedError ? error.retryAfterMs : 0),
                );
            }
        }
    }
    async pollEvents({ after = null, maxEvents = 100, waitMs = 20_000 } = {}) {
        if (!Number.isInteger(maxEvents) || maxEvents < 1 || maxEvents > 100)
            throw new TypeError("maxEvents must be an integer in 1..100");
        if (!Number.isInteger(waitMs) || waitMs < 0 || waitMs > 30_000)
            throw new TypeError("waitMs must be an integer in 0..30000");
        return this.call(
            "EventService",
            "poll",
            { after_cursor: after ?? "", max_events: maxEvents, wait_ms: waitMs },
            { retryable: true },
        );
    }
    async *tailEvents({
        after = null,
        maxEvents = 100,
        waitMs = 20_000,
        onCursor = null,
        onTruncated = null,
    } = {}) {
        let cursor = after;
        while (true) {
            const batch = await this.pollEvents({ after: cursor, maxEvents, waitMs });
            if (batch.truncated) onTruncated?.(batch);
            for (const event of batch.events) {
                yield event;
                cursor = event.cursor;
                onCursor?.(cursor);
            }
            if (batch.events.length === 0) cursor = batch.next_cursor ?? cursor;
            if (waitMs === 0 && batch.events.length === 0) return;
        }
    }
}

/**
 * One service of the API. It has a method for each method of the service in the
 * IDL, which takes the IDL's argument names: `client.devices.getDevice({ dev_eui })`.
 */
export class Namespace {
    constructor(client, service) {
        this.client = client;
        this.service = service;
        for (const [method, { args }] of Object.entries(services[service]))
            this[method] = (values = {}, options) => {
                const unknown = Object.keys(values).find((name) => !args.includes(name));
                if (unknown !== undefined)
                    throw new TypeError(
                        `${service}.${method} has no argument '${unknown}'; it takes: ${args.join(", ") || "none"}`,
                    );
                return this.call(method, values, options);
            };
    }
    call(method, args, options) {
        return this.client.call(this.service, method, args, options);
    }
    list(method, { pageSize, cursor = null, itemKey = "items", ...filters } = {}) {
        return paginate(
            ({ limit, cursor: next }) =>
                this.call(method, { page: { limit, cursor: next }, ...filters }),
            { pageSize, cursor, itemKey },
        );
    }
    fetchPage(method, { pageSize, cursor = null, ...filters } = {}) {
        if (pageSize != null && (!Number.isInteger(pageSize) || pageSize < 1 || pageSize > 100))
            throw new TypeError("pageSize must be an integer in 1..100");
        return this.call(method, { page: { limit: pageSize ?? null, cursor }, ...filters });
    }
}
