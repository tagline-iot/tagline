/** Secure random bytes. Lambda replaces this module with `tagline:crypto`. */
export function randomBytes(size) {
    if (!globalThis.crypto?.getRandomValues)
        throw new Error(
            "secure random source unavailable; provide globalThis.crypto.getRandomValues",
        );
    return globalThis.crypto.getRandomValues(new Uint8Array(size));
}
