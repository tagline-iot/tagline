export async function* paginate(fetchPage, { pageSize, cursor = null, itemKey = "items" } = {}) {
    if (pageSize != null && (!Number.isInteger(pageSize) || pageSize < 1 || pageSize > 100))
        throw new TypeError("pageSize must be an integer in 1..100");
    const seen = new Set();
    let next = cursor;
    while (true) {
        const page = await fetchPage({ limit: pageSize ?? null, cursor: next });
        for (const item of page[itemKey]) yield item;
        next = page.next_cursor ?? null;
        if (next == null || next === "") return;
        if (seen.has(next)) throw new Error("server returned a repeated pagination cursor");
        seen.add(next);
    }
}
