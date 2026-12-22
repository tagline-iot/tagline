// Document trigger on users updates: keeps the copy of a user's name in
// their posts (`authorName`, see blog.js) current. This is the extended
// reference pattern of ADR-0014: lists read the copy without an include,
// and this trigger is the one place that writes it.
//
// It pages through the posts by the indexed `authorId`, a bounded batch at a
// time, each batch in its own transaction. Posts that already have the name
// are skipped, so a retry or a second run repeats nothing.
// event = {collection, id, op, seq, version, data, committedAtMs}
import { db, transaction } from "tagline:data";

const batch = 50;

export async function handler(event) {
    const name = event.data?.name;
    if (typeof name !== "string") return { updated: 0 };
    let updated = 0;
    let cursor = null;
    do {
        const page = await db.query("posts", {
            where: [["authorId", "==", event.id]],
            limit: batch,
            cursor,
        });
        const stale = page.docs.filter((post) => post.data.authorName !== name);
        if (stale.length) {
            // The read version: a post changed since the read is not
            // overwritten; the transaction fails and the trigger is retried.
            transaction((tx) => {
                for (const post of stale)
                    tx.db.update("posts", post.id, { authorName: name }, post.version);
            });
            updated += stale.length;
        }
        cursor = page.cursor;
    } while (cursor);
    return { user: event.id, updated };
}
