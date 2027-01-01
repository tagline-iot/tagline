/**
 * The leaf values of an object, as the API takes them: `{ valve: { open: true } }`
 * becomes `[{ path: "valve.open", boolean_value: true }]`. Integers are raw,
 * before the scale of the schema. An array holds the elements of an array
 * field, a `Uint8Array` the content of a bytes field.
 */
export function payloadValues(object) {
    if (object === null || typeof object !== "object" || ArrayBuffer.isView(object))
        throw new TypeError("payload values must be an object of fields");
    const values = [];
    const add = (path, value) => {
        if (Number.isSafeInteger(value)) values.push({ path, integer_value: value });
        else if (typeof value === "boolean") values.push({ path, boolean_value: value });
        else if (value instanceof Uint8Array)
            values.push({ path, bytes_value: Array.from(value) });
        else if (Array.isArray(value))
            value.forEach((item, index) => {
                add(`${path}[${index}]`, item);
            });
        else if (value !== null && typeof value === "object")
            for (const [name, item] of Object.entries(value))
                add(path ? `${path}.${name}` : name, item);
        else throw new TypeError(`${path} must be an integer, a boolean or a Uint8Array`);
    };
    add("", object);
    return values;
}

/** Values for a request: a list of `{ path, ... }` as it is, an object by `payloadValues`. */
export function valueList(values) {
    return Array.isArray(values) ? values : payloadValues(values);
}

/**
 * The bytes of a binary field of a response. The host gives them as a string
 * if they are valid UTF-8, and as an array of numbers otherwise.
 */
export function payloadBytes(value) {
    if (typeof value !== "string") return Uint8Array.from(value);
    // The functions runtime has no TextEncoder.
    const encoded = encodeURIComponent(value).match(/%..|./g) ?? [];
    return Uint8Array.from(encoded, (part) =>
        part.length === 3 ? Number.parseInt(part.slice(1), 16) : part.charCodeAt(0),
    );
}
