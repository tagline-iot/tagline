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

export const admin = new AdminClient();

export async function allPages(fetchPage, key) {
    const values = [];
    let cursor = null;
    do {
        const page = await fetchPage({ cursor, limit: 100 });
        values.push(...(page[key] || []));
        cursor = page.next_cursor ?? null;
    } while (cursor);
    return values;
}

export function formValues(req) {
    return Object.fromEntries(
        Object.entries(req.body || {}).map(([key, value]) => [key, String(value ?? "").trim()]),
    );
}

export function operationId() {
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
    immutable_version:
        "This version is already registered with a different definition. Use a new version number.",
    revision_mismatch: "Someone else changed this in the meantime. Try again.",
};

export function describeError(error) {
    if (error instanceof AdminConflictError)
        return conflicts[error.reason] ?? `The change is not possible: ${error.reason}.`;
    if (error instanceof AdminInvalidError)
        return `The value${error.field && ` of ${error.field.split(".").pop().replaceAll("_", " ")}`} is not valid (${error.reason.replaceAll("_", " ")}).`;
    if (error instanceof AdminNotFoundError)
        return `The ${resourceName(error.resource)} ${error.id} does not exist.`;
    if (error instanceof AdminResourceInUseError)
        return `Still in use by: ${error.dependents.map(({ resource, id }) => `${resourceName(resource)} ${id}`).join(", ")}.`;
    if (error instanceof AdminOverloadedError) return "The LNS is busy. Try again in a moment.";
    if (error instanceof AdminUnavailableError || error instanceof AdminTransportError)
        return "The LNS is not available right now. Try again in a moment.";
    return error.message;
}
