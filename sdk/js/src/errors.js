export class TaglineError extends Error {
    constructor(message, { requestId = null, cause } = {}) {
        super(message, { cause });
        this.name = new.target.name;
        this.requestId = requestId;
    }
}
export class AuthenticationError extends TaglineError {}
export class PermissionDeniedError extends TaglineError {
    constructor(scope, options) {
        super(`permission denied: requires scope ${scope}`, options);
        this.requiredScope = scope;
    }
}
export class InvalidArgumentError extends TaglineError {
    constructor(field, reason, options) {
        super(`invalid argument ${field}: ${reason}`, options);
        this.field = field;
        this.reason = reason;
    }
}
export class NotFoundError extends TaglineError {
    constructor(resource, id, options) {
        super(`not found: ${resource} ${id}`, options);
        this.resource = resource;
        this.id = id;
    }
}
export class ConflictError extends TaglineError {
    constructor(reason, currentRevision = null, options) {
        super(`conflict: ${reason}`, options);
        this.reason = reason;
        this.currentRevision = currentRevision;
    }
}
export class ResourceInUseError extends TaglineError {
    constructor(dependents, options) {
        super("resource is in use", options);
        this.dependents = Object.freeze([...dependents]);
    }
}
export class OverloadedError extends TaglineError {
    constructor(retryAfterMs, options) {
        super("server overloaded", options);
        this.retryAfterMs = retryAfterMs;
    }
}
export class UnavailableError extends TaglineError {}
export class ServerError extends TaglineError {}
export class TransportError extends TaglineError {}
export class PoolTimeoutError extends TaglineError {}

// Adapter errors should use these constructors or expose `kind` and the matching fields.
export function mapRpcError(error, requestId) {
    if (error instanceof TaglineError) {
        if (error.requestId == null) error.requestId = requestId;
        return error;
    }
    const options = { requestId };
    switch (error?.kind) {
        case "unauthenticated":
            return new AuthenticationError(`authentication failed: ${error.reason}`, options);
        case "permission_denied":
            return new PermissionDeniedError(error.required_scope, options);
        case "invalid_argument":
            return new InvalidArgumentError(error.field, error.reason, options);
        case "not_found":
            return new NotFoundError(error.resource, error.id, options);
        case "conflict":
            return new ConflictError(error.reason, error.current_revision ?? null, options);
        case "resource_in_use":
            return new ResourceInUseError(error.dependents ?? [], options);
        case "overloaded":
            return new OverloadedError(error.retry_after_ms ?? 0, options);
        case "unavailable":
            return new UnavailableError("service unavailable", options);
        case "transport":
            return new TransportError("transport failure", options);
        case "application":
            return new ServerError("server protocol error", options);
        default:
            return new TransportError("RPC call failed", options);
    }
}
