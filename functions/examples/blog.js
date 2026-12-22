// HTTP lambda over related collections (ADR-0014, ADR-0015). Posts refer to
// users by `authorId` and to tags by the array `tagIds`, and keep a copy of
// the author's name in `authorName` for lists (blog-authors.js keeps it
// current). Comments refer to posts by `postId`.
//
// deploy.sh declares the links, which also index the fields:
//   posts.authorId   -> users  onDelete restrict (a user with posts stays)
//   posts.tagIds     -> tags   onDelete nullify  (a deleted tag leaves the posts)
//   comments.postId  -> posts  onDelete cascade  (a deleted post takes its comments)
// nullify and cascade run after the delete, in batches from the outbox: for a
// moment the posts still name the tag, and the comments are still there.
//
// POST /fn/<tenant>/blog with {op, ...}:
//   {op: "seed"}                          example users, tags and posts
//   {op: "feed", cursor?}                 newest posts with author and tags
//   {op: "byAuthor", authorId}            a user's posts (indexed lookup)
//   {op: "post", id}                      one post with its references
//   {op: "comments", postId}              a post's comments
//   {op: "removeUser", id}                409 while the user has posts
//   {op: "removePost", id}                its comments follow (cascade)
//   {op: "removeTag", id}                 it leaves the posts (nullify)
//   {op: "rename", id, name}              fires blog-authors.js
import { db } from "tagline:data";

// One round trip for the page and everything it refers to. The includes
// leave out `from`: the declared links name the collections.
const references = [{ field: "authorId" }, { field: "tagIds" }];

// A post with its references resolved from `included`. A reference to a
// missing document has no entry there; the post shows it as null.
function view(post, included) {
    const author = included.users?.[post.data.authorId];
    return {
        id: post.id,
        title: post.data.title,
        author: author ? { id: author.id, name: author.data.name } : null,
        tags: post.data.tagIds.map((id) => included.tags?.[id]?.data.label ?? null),
    };
}

const ops = {
    async seed() {
        const users = { u1: "Ann", u2: "Ben" };
        for (const [id, name] of Object.entries(users)) await db.set("users", id, { name });
        for (const [id, label] of Object.entries({ t1: "zig", t2: "sqlite", t3: "js" }))
            await db.set("tags", id, { label });
        const posts = [
            ["p1", "Hello", "u1", ["t1", "t2"], 1],
            ["p2", "Links", "u1", ["t2"], 2],
            ["p3", "Batches", "u2", ["t1", "t3"], 3],
        ];
        for (const [id, title, authorId, tagIds, publishedAt] of posts) {
            await db.set("posts", id, {
                title,
                authorId,
                authorName: users[authorId],
                tagIds,
                publishedAt,
            });
        }
        const comments = [
            ["c1", "p1", "First!"],
            ["c2", "p3", "Nice"],
            ["c3", "p3", "Agreed"],
        ];
        for (const [id, postId, text] of comments) await db.set("comments", id, { postId, text });
        return {
            statusCode: 201,
            body: { users: 2, tags: 3, posts: posts.length, comments: comments.length },
        };
    },

    async feed({ cursor }) {
        const page = await db.query("posts", {
            orderBy: ["publishedAt", "desc"],
            limit: 20,
            cursor,
            include: references,
        });
        return { posts: page.docs.map((post) => view(post, page.included)), cursor: page.cursor };
    },

    // The reverse direction is a query on the referring field, which the
    // link indexed. The copied name is enough for a list.
    async byAuthor({ authorId }) {
        const page = await db.query("posts", {
            where: [["authorId", "==", authorId]],
            orderBy: ["publishedAt", "desc"],
            limit: 20,
        });
        return page.docs.map((post) => ({
            id: post.id,
            title: post.data.title,
            authorName: post.data.authorName,
        }));
    },

    async post({ id }) {
        const post = await db.get("posts", id, { include: references });
        if (!post) return { statusCode: 404, body: { error: "no such post" } };
        return view(post, post.included);
    },

    async comments({ postId }) {
        const page = await db.query("comments", { where: [["postId", "==", postId]], limit: 100 });
        return page.docs.map((comment) => ({ id: comment.id, text: comment.data.text }));
    },

    // The comments go after the post, from the outbox.
    async removePost({ id }) {
        return { deleted: await db.delete("posts", id) };
    },

    // The tag goes from the posts' tagIds after it, from the outbox.
    async removeTag({ id }) {
        return { deleted: await db.delete("tags", id) };
    },

    async removeUser({ id }) {
        try {
            return { deleted: await db.delete("users", id) };
        } catch (e) {
            if (e.code !== "failed-precondition") throw e;
            return { statusCode: 409, body: { error: "user still has posts", detail: e.message } };
        }
    },

    async rename({ id, name }) {
        const updated = await db.update("users", id, { name });
        return { id, version: updated.version };
    },
};

export async function handler(event) {
    const op = ops[event?.op];
    if (!op)
        return {
            statusCode: 400,
            body: { error: `expected {op: ${Object.keys(ops).join(" | ")}}` },
        };
    return op(event);
}
