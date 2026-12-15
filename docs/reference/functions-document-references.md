# Document references in tagline:data

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Shapes](#shapes)
- [Reading references](#reading-references)
- [Links](#links)
- [Copied fields](#copied-fields)
- [Errors](#errors)

</details>
<!-- docs-nav:end -->

How documents in one collection refer to documents in another, and how a
function or an HTTP client reads them together. The decision and its
reasons are in
[ADR-0014](../adr/0014-document-references-between-collections.md), and
for the `nullify` and `cascade` delete rules in
[ADR-0015](../adr/0015-bounded-ondelete-nullify-and-cascade-through-the-outbox.md). The
example is [`functions/examples/blog.js`](../../functions/examples/blog.js),
with the trigger
[`blog-authors.js`](../../functions/examples/blog-authors.js) and the
check [`blog-smoke.sh`](../../functions/examples/blog-smoke.sh).

## Shapes

A reference is a field that holds the id of another document, as a string
or as an array of strings:

```json
{"title": "Hello", "authorId": "u1", "tagIds": ["t1", "t2"]}
```

| Shape | Stored as | Read with | Kept current by |
| --- | --- | --- | --- |
| Embedded | an object or array inside the document | the document | the document's own writes |
| Reference | an id, or an array of ids | `include`, `getMany` | nothing: it is the id |
| Copied fields (extended reference) | `authorName` beside `authorId` | the document | a `document` trigger on the source |

- Embed data that belongs to one document only and stays within the
  document size limit.
- Refer by id to data that other documents share or that changes on its own.
- Copy a few fields beside the id when lists need them without an include,
  and keep the copy current with a trigger (see
  [Copied fields](#copied-fields)).

The store does not check on create or update that a referenced document
exists. A reference to a missing document is read as absent.

## Reading references

### `db.getMany(collection, ids)`

Reads up to 100 documents by id in one call. The answer has one entry per
id, in order: the document, or `null` for a missing one.

```js
const [ann, nobody] = await db.getMany("users", ["u1", "u404"]);
```

### `include`

`db.get`, `db.query`, their `tx.db` forms and the HTTP reads take an
`include` list. Each entry names a field of the documents read and the
collection its ids are in:

```js
const page = await db.query("posts", {
    orderBy: ["publishedAt", "desc"],
    limit: 20,
    include: [{ field: "authorId", from: "users" }, { field: "tagIds", from: "tags" }],
});
// page = {docs: [...], cursor, included: {users: {u1: doc}, tags: {t1: doc, t2: doc}}}
const post = page.docs[0];
const author = page.included.users?.[post.data.authorId];

const one = await db.get("posts", "p1", { include: [{ field: "authorId", from: "users" }] });
// one.included.users.u1
```

- `docs` are returned unchanged. The referenced documents are in
  `included`, grouped by collection and keyed by id, each once however many
  documents refer to it.
- A missing referenced document has no entry in `included`.
- `field` may be a dotted path (`meta.editorId`). Its value may be a string
  or an array of strings; other values are skipped.
- Includes are one level deep: the documents in `included` are not resolved
  further.
- Entries with the same `from` share one group.
- `from` may be left out when the field has a declared link (see
  [Links](#links)); the link's target is used.
- Outside a transaction, the page and its references are read in one
  SQLite read transaction, so they come from one snapshot. Inside
  `transaction()`, references see the transaction's own writes.
- The function needs the read grant on the collection read and on every
  `from` collection.

| Limit | Value |
| --- | --- |
| Entries in `include` | 4 |
| Referenced ids in one call, all entries together | 1,000 |
| Ids in one `getMany` | 100 |

Referenced ids are read in batches of 100.

### HTTP

| Request | `include` |
| --- | --- |
| `GET /api/data/:tenant/:collection/:id` | `?include=authorId:users,tagIds:tags`, or `?include=authorId` through a link |
| `POST /api/query/:tenant/:collection` | `"include": [{"field": "authorId", "from": "users"}]` in the body |
| `POST /api/batch-get/:tenant/:collection` | `{"ids": [...], "include": [...]}` |

The answer has `"included": {collection: {id: document}}` beside the
document or documents.

### Reverse lookups

The other direction, the documents that refer to one, is a query on the
referring field:

```js
await db.query("posts", { where: [["authorId", "==", "u1"]] });
```

Declare an index on the field (`PUT /api/indexes/:tenant/posts/authorId`),
or a link, which declares it. A field that holds an array of ids cannot be
queried for one of its elements; keep such lookups to a scan of a small
collection, or store the relation the other way round.

## Links

A link declares that a field of a collection holds ids of a target
collection, with a rule for deletes:

```sh
curl -u admin:admin -X PUT http://127.0.0.1:9080/api/links/acme/posts/authorId \
    -d '{"target": "users", "onDelete": "restrict"}'
```

| Request | Does |
| --- | --- |
| `GET /api/links/:tenant/:collection` | the collection's links: `{"collection", "links": [{"field", "target", "onDelete"}]}` |
| `PUT /api/links/:tenant/:collection/:field` | declares or changes a link: `{"target", "onDelete": "ignore" \| "restrict" \| "nullify" \| "cascade"}`; `onDelete` defaults to `ignore`. 409 `link_conflict`: see [Delete rules](#delete-rules) |
| `DELETE /api/links/:tenant/:collection/:field` | removes the link; the field's index stays. 404 when there is none |

- Declaring a link also declares the index on the field.
- With any rule, includes can leave out `from` for the field.
- A document refers to a target through a string field holding its id or
  an array holding it. A document that refers to itself is not affected by
  its own delete.

### Delete rules

| `onDelete` | When a target document is deleted | When |
| --- | --- | --- |
| `ignore` | nothing; the references dangle | — |
| `restrict` | the delete fails while a document refers to it | in the delete |
| `nullify` | a string field holding the id becomes `null`; the id is removed from an array field, which keeps its other values | after the delete, in batches |
| `cascade` | the referring documents are deleted, with their own collection's rules | after the delete, in batches |

- The rules hold for deletes through functions, HTTP and triggers.
- `restrict` on an array field reads the referring collection's documents
  whose field is an array, within the query step budget. On a collection
  too large for it the delete fails with `resource-exhausted`; string
  fields are an index lookup. `nullify` and `cascade` find the documents
  the same way.
- `nullify` and `cascade`
  ([ADR-0015](../adr/0015-bounded-ondelete-nullify-and-cascade-through-the-outbox.md)):
  - The delete commits at once and queues the work in the tenant's outbox,
    in the same transaction. Until the work has run, the referring
    documents still name the deleted id; an `include` shows it as absent.
  - The server runs the work in batches of up to 100 writes, each in its
    own transaction, until no document refers to the id. Readers can see a
    part of the work done.
  - Each write is a new version in the change feed: document triggers see
    the updates and deletes.
  - A cascaded delete applies its own collection's rules, so cascades
    chain: deleting a post deletes its comments, and their replies.
  - If a document with the deleted id is created before the work runs,
    the work is dropped: the references are valid again.
  - A failed batch is retried, then left as a dead outbox event; the
    server log has each batch as `link_actions` and each failure as
    `link_actions_failed`. Until it is queued again, the references it
    was to change stay in place:

    | Request | Does |
    | --- | --- |
    | `GET /api/link-actions/:tenant` | the dead batches, oldest first, at most 100: `{"dead": [{"eventId", "collection", "id", "part", "attempts", "createdAtMs", "lastError"}]}`; `collection`, `id` and `part` are null when the payload does not parse |
    | `POST /api/link-actions/:tenant/requeue` | queues them again with a fresh attempt count: `{"eventIds": [...]}` (1 to 100) or an empty body for the oldest 100. Answers `{"requeued": n}`; unknown ids are skipped |
- A link is refused (409 `link_conflict`) when a cascade could delete from
  a collection that a `restrict` link protects: no `restrict` link may
  target the source collection of a `cascade` link. The check is on the
  declared links, so a batch never meets a refusal.
- `nullify` and `cascade` need the server. Under `tagline-fn run --data`
  such a delete fails with `failed-precondition`.

## Copied fields

A copy of a field, such as the author's name in each post, is kept current
by a `document` trigger on the source collection. `blog-authors.js` does
this for `users` updates:

```js
export async function handler(event) {
    const name = event.data?.name;
    let cursor = null;
    do {
        const page = await db.query("posts", { where: [["authorId", "==", event.id]], limit: 50, cursor });
        const stale = page.docs.filter((post) => post.data.authorName !== name);
        transaction((tx) => {
            for (const post of stale) tx.db.update("posts", post.id, { authorName: name }, post.version);
        });
        cursor = page.cursor;
    } while (cursor);
}
```

- The trigger runs after the source change commits, so readers see the old
  copy until it has run.
- Each page is a bounded batch in its own transaction. The expected version
  keeps a post that changed since the read from being overwritten: the
  transaction fails and the invocation is retried.
- Posts that already hold the value are skipped, so a retry repeats no
  writes.
- Deploy it with `--on users:update --documents users=r --documents posts=rw`.

## Errors

| Cause | In a function (`e.code`) | Over HTTP |
| --- | --- | --- |
| `include` is not `[{field, from?}]`, or has more than 4 entries | `invalid-argument` | 400 `invalid_query` |
| An entry without `from` on a field with no link | `invalid-argument` | 400 `unknown_link` |
| No read grant on a `from` collection | `permission-denied` | (admin API: not applicable) |
| More than 1,000 referenced ids, or more than 100 ids in `getMany` | `resource-exhausted` | 400 `too_many_ids` |
| A delete refused by a `restrict` link | `failed-precondition`; a transaction it was in goes on | 409 `referenced`, with the referring `collection`, `id` and `field` |
| A delete that needs `nullify` or `cascade` work where nothing can run it (`tagline-fn run --data`) | `failed-precondition` | 409 `link_actions_unavailable` |
| A link that lets a cascade reach a `restrict` target | (admin API only) | 409 `link_conflict` |
