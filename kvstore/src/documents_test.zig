const std = @import("std");
const kv = @import("root.zig");
const docs = kv.documents;

const testing = std.testing;
const limits = docs.Limits{};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    path: []u8,
    store: kv.Store,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
        defer testing.allocator.free(directory);
        const path = try std.fs.path.join(testing.allocator, &.{ directory, "documents.db" });
        errdefer testing.allocator.free(path);
        const store = try kv.Store.open(testing.allocator, path, &.{});
        return .{ .tmp = tmp, .path = path, .store = store };
    }

    fn deinit(self: *Fixture) void {
        self.store.close();
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, op: docs.WriteOp) !?docs.Write {
        return docs.write(&self.store, op, limits);
    }

    fn expectData(self: *Fixture, collection: []const u8, id: []const u8, expected_json: []const u8, expected_version: i64) !void {
        var document = (try docs.get(&self.store, testing.allocator, collection, id, limits)) orelse return error.TestExpectedDocument;
        defer document.deinit();
        try expectJsonEqual(expected_json, document.data);
        try testing.expectEqual(expected_version, document.version);
    }
};

fn expectJsonEqual(expected: []const u8, actual: []const u8) !void {
    const a = try std.json.parseFromSlice(std.json.Value, testing.allocator, expected, .{});
    defer a.deinit();
    const b = try std.json.parseFromSlice(std.json.Value, testing.allocator, actual, .{});
    defer b.deinit();
    const left = try std.json.Stringify.valueAlloc(testing.allocator, a.value, .{});
    defer testing.allocator.free(left);
    const right = try std.json.Stringify.valueAlloc(testing.allocator, b.value, .{});
    defer testing.allocator.free(right);
    try testing.expectEqualStrings(left, right);
}

test "documents: create, set, merge-patch update and delete keep versions and compare-and-swap" {
    var f = try Fixture.init();
    defer f.deinit();

    const created = (try f.write(.{ .create = .{ .collection = "devices", .id = "d1", .data = "{\"name\":\"a\",\"tags\":{\"x\":1}}" } })).?;
    try testing.expectEqual(docs.ChangeOp.create, created.op);
    try testing.expectEqual(@as(i64, 1), created.version);
    try testing.expectError(error.DuplicateKey, f.write(.{ .create = .{ .collection = "devices", .id = "d1", .data = "{}" } }));

    // Merge patch: null removes a member, nested objects merge.
    const updated = (try f.write(.{ .update = .{ .collection = "devices", .id = "d1", .patch = "{\"tags\":{\"x\":null,\"y\":2},\"on\":true}", .expected_version = 1 } })).?;
    try testing.expectEqual(@as(i64, 2), updated.version);
    try f.expectData("devices", "d1", "{\"name\":\"a\",\"tags\":{\"y\":2},\"on\":true}", 2);

    try testing.expectError(error.Conflict, f.write(.{ .update = .{ .collection = "devices", .id = "d1", .patch = "{}", .expected_version = 1 } }));
    try testing.expectError(error.Conflict, f.write(.{ .set = .{ .collection = "devices", .id = "d1", .data = "{}", .expected_version = 0 } }));
    try testing.expectError(error.NotFound, f.write(.{ .update = .{ .collection = "devices", .id = "missing", .patch = "{}" } }));
    try testing.expectError(error.NotFound, f.write(.{ .set = .{ .collection = "devices", .id = "missing", .data = "{}", .expected_version = 3 } }));

    const replaced = (try f.write(.{ .set = .{ .collection = "devices", .id = "d1", .data = "{\"name\":\"b\"}", .expected_version = 2 } })).?;
    try testing.expectEqual(docs.ChangeOp.update, replaced.op);
    try f.expectData("devices", "d1", "{\"name\":\"b\"}", 3);
    const inserted = (try f.write(.{ .set = .{ .collection = "devices", .id = "d2", .data = "{}", .expected_version = 0 } })).?;
    try testing.expectEqual(docs.ChangeOp.create, inserted.op);

    try testing.expectError(error.Conflict, f.write(.{ .delete = .{ .collection = "devices", .id = "d1", .expected_version = 1 } }));
    const deleted = (try f.write(.{ .delete = .{ .collection = "devices", .id = "d1", .expected_version = 3 } })).?;
    try testing.expectEqual(@as(i64, 4), deleted.version);
    try testing.expect((try docs.get(&f.store, testing.allocator, "devices", "d1", limits)) == null);
    try testing.expect((try f.write(.{ .delete = .{ .collection = "devices", .id = "d1" } })) == null);
    try testing.expectError(error.NotFound, f.write(.{ .delete = .{ .collection = "devices", .id = "d1", .expected_version = 4 } }));
}

test "documents: bodies must be JSON objects and names are validated" {
    var f = try Fixture.init();
    defer f.deinit();
    try testing.expectError(error.InvalidDocument, f.write(.{ .create = .{ .collection = "c", .id = "a", .data = "[1,2]" } }));
    try testing.expectError(error.InvalidDocument, f.write(.{ .create = .{ .collection = "c", .id = "a", .data = "{\"a\":" } }));
    try testing.expectError(error.InvalidDocument, f.write(.{ .update = .{ .collection = "c", .id = "a", .patch = "3" } }));
    try testing.expectError(error.InvalidCollection, f.write(.{ .create = .{ .collection = "bad'name", .id = "a", .data = "{}" } }));
    try testing.expectError(error.InvalidCollection, f.write(.{ .create = .{ .collection = "", .id = "a", .data = "{}" } }));
    try testing.expectError(error.InvalidDocumentId, f.write(.{ .create = .{ .collection = "c", .id = "a/b", .data = "{}" } }));
    try testing.expectError(error.InvalidDocumentId, f.write(.{ .create = .{ .collection = "c", .id = "", .data = "{}" } }));
    const small = docs.Limits{ .max_document_bytes = 16 };
    try testing.expectError(error.DocumentTooLarge, docs.write(&f.store, .{ .create = .{ .collection = "c", .id = "a", .data = "{\"a\":\"0123456789abcdef\"}" } }, small));
    _ = try docs.write(&f.store, .{ .create = .{ .collection = "c", .id = "a", .data = "{\"a\":1}" } }, small);
    try testing.expectError(error.DocumentTooLarge, docs.write(&f.store, .{ .update = .{ .collection = "c", .id = "a", .patch = "{\"b\":\"0123456789\"}" } }, small));
    try f.expectData("c", "a", "{\"a\":1}", 1);
}

test "change feed: every write has one ordered change row with its post-image" {
    var f = try Fixture.init();
    defer f.deinit();
    try testing.expectEqual(@as(i64, 0), try docs.headSeq(&f.store));
    _ = try f.write(.{ .create = .{ .collection = "c", .id = "a", .data = "{\"n\":1}" } });
    _ = try f.write(.{ .update = .{ .collection = "c", .id = "a", .patch = "{\"n\":2}" } });
    _ = try f.write(.{ .create = .{ .collection = "d", .id = "b", .data = "{}" } });
    _ = try f.write(.{ .delete = .{ .collection = "c", .id = "a" } });
    try testing.expectEqual(@as(i64, 4), try docs.headSeq(&f.store));

    var page = try docs.changesSince(&f.store, testing.allocator, 0, 3);
    defer page.deinit();
    try testing.expectEqual(@as(usize, 3), page.changes.len);
    try testing.expectEqual(@as(i64, 4), page.head);
    try testing.expectEqual(docs.ChangeOp.create, page.changes[0].op);
    try expectJsonEqual("{\"n\":1}", page.changes[0].data.?);
    try testing.expectEqual(docs.ChangeOp.update, page.changes[1].op);
    try testing.expectEqual(@as(i64, 2), page.changes[1].version);
    try expectJsonEqual("{\"n\":2}", page.changes[1].data.?);
    try testing.expectEqualStrings("d", page.changes[2].collection);

    var rest = try docs.changesSince(&f.store, testing.allocator, page.next(0), 10);
    defer rest.deinit();
    try testing.expectEqual(@as(usize, 1), rest.changes.len);
    try testing.expectEqual(docs.ChangeOp.delete, rest.changes[0].op);
    try testing.expectEqual(@as(i64, 3), rest.changes[0].version);
    try testing.expect(rest.changes[0].data == null);
    try testing.expectEqual(@as(i64, 4), rest.next(4));
}

test "transactions: documents, KV and outbox commit or roll back together" {
    var f = try Fixture.init();
    defer f.deinit();
    {
        var tx = try f.store.beginTransaction();
        _ = try docs.writeIn(&tx, .{ .create = .{ .collection = "c", .id = "a", .data = "{}" } }, limits);
        try tx.putRaw("k", "v");
        try tx.enqueue(.{ .tenant_id = "t", .event_id = "e1", .destination = "d", .event_type = "x", .aggregate_id = "a", .payload = "p" });
        // A conflict leaves the transaction usable.
        try testing.expectError(error.Conflict, docs.writeIn(&tx, .{ .update = .{ .collection = "c", .id = "a", .patch = "{}", .expected_version = 7 } }, limits));
        try testing.expect(tx.isActive());
        try tx.rollback();
    }
    try testing.expect((try docs.get(&f.store, testing.allocator, "c", "a", limits)) == null);
    try testing.expect((try f.store.getRaw(testing.allocator, "k")) == null);
    try testing.expectEqual(@as(i64, 0), try docs.headSeq(&f.store));
    {
        var tx = try f.store.beginTransaction();
        _ = try docs.writeIn(&tx, .{ .create = .{ .collection = "c", .id = "a", .data = "{}" } }, limits);
        try docs.setCursor(&tx, "consumer", 1);
        try tx.putRaw("k", "v");
        try tx.commit();
    }
    try f.expectData("c", "a", "{}", 1);
    try testing.expectEqual(@as(?i64, 1), try docs.getCursor(&f.store, "consumer"));
    const value = (try f.store.getRaw(testing.allocator, "k")).?;
    testing.allocator.free(value);
}

fn seedNumbers(f: *Fixture) !void {
    // n: 0..9, with nulls and a string mixed in, and a parity tag.
    var buffer: [96]u8 = undefined;
    for (0..10) |i| {
        var id_buffer: [8]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buffer, "id{d}", .{i});
        const data = try std.fmt.bufPrint(&buffer, "{{\"n\":{d},\"odd\":{s},\"meta\":{{\"rank\":{d}}}}}", .{ i, if (i % 2 == 1) "true" else "false", 10 - i });
        _ = try f.write(.{ .create = .{ .collection = "nums", .id = id, .data = data } });
    }
    _ = try f.write(.{ .create = .{ .collection = "nums", .id = "nn1", .data = "{\"odd\":false}" } });
    _ = try f.write(.{ .create = .{ .collection = "nums", .id = "nn2", .data = "{\"n\":null}" } });
    _ = try f.write(.{ .create = .{ .collection = "other", .id = "id1", .data = "{\"n\":1}" } });
}

fn queryIds(f: *Fixture, json: []const u8, query_limits: docs.Limits) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const spec = try docs.parseQuery(arena.allocator(), json, query_limits);
    var page = try docs.query(&f.store, testing.allocator, "nums", spec, query_limits);
    defer page.deinit();
    var out: std.ArrayList(u8) = .empty;
    for (page.documents, 0..) |document, i| {
        if (i != 0) try out.append(testing.allocator, ',');
        try out.appendSlice(testing.allocator, document.id);
    }
    return out.toOwnedSlice(testing.allocator);
}

fn expectIds(f: *Fixture, json: []const u8, expected: []const u8) !void {
    const ids = try queryIds(f, json, limits);
    defer testing.allocator.free(ids);
    try testing.expectEqualStrings(expected, ids);
}

test "queries: filters, nested fields, ordering and null handling" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedNumbers(&f);
    try expectIds(&f, "{\"where\":[[\"n\",\">=\",7]]}", "id7,id8,id9");
    try expectIds(&f, "{\"where\":[[\"odd\",\"==\",true],[\"n\",\"<\",5]]}", "id1,id3");
    try expectIds(&f, "{\"where\":[[\"n\",\"in\",[2,4,\"x\"]]]}", "id2,id4");
    try expectIds(&f, "{\"where\":[[\"n\",\"==\",null]]}", "nn1,nn2");
    try expectIds(&f, "{\"where\":[[\"meta.rank\",\"<=\",2]],\"orderBy\":\"meta.rank\"}", "id9,id8");
    try expectIds(&f, "{\"where\":[[\"n\",\"!=\",null],[\"n\",\"!=\",3]],\"orderBy\":[\"n\",\"desc\"],\"limit\":3}", "id9,id8,id7");
    // Ascending order puts missing values first, descending puts them last.
    try expectIds(&f, "{\"orderBy\":\"n\",\"limit\":3}", "nn1,nn2,id0");
    try expectIds(&f, "{\"where\":[[\"n\",\"<\",1]],\"orderBy\":[\"n\",\"desc\"]}", "id0");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.InvalidQuery, docs.parseQuery(a, "{\"where\":[[\"n\",\"~\",1]]}", limits));
    try testing.expectError(error.InvalidQuery, docs.parseQuery(a, "{\"select\":1}", limits));
    try testing.expectError(error.InvalidField, docs.query(&f.store, testing.allocator, "nums", try docs.parseQuery(a, "{\"where\":[[\"a'b\",\"==\",1]]}", limits), limits));
    try testing.expectError(error.InvalidQuery, docs.query(&f.store, testing.allocator, "nums", try docs.parseQuery(a, "{\"where\":[[\"n\",\">\",null]]}", limits), limits));
    try testing.expectError(error.InvalidLimit, docs.query(&f.store, testing.allocator, "nums", .{ .limit = 0 }, limits));
}

fn collectAllPages(f: *Fixture, base_json: []const u8, page_size: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var cursor: ?[]u8 = null;
    defer if (cursor) |value| testing.allocator.free(value);
    var pages: usize = 0;
    while (true) : (pages += 1) {
        if (pages > 50) return error.TestTooManyPages;
        var spec = try docs.parseQuery(arena.allocator(), base_json, limits);
        spec.limit = page_size;
        spec.cursor = cursor;
        var page = try docs.query(&f.store, testing.allocator, "nums", spec, limits);
        defer page.deinit();
        for (page.documents) |document| {
            if (out.items.len != 0) try out.append(testing.allocator, ',');
            try out.appendSlice(testing.allocator, document.id);
        }
        if (cursor) |value| testing.allocator.free(value);
        cursor = null;
        if (page.cursor) |next| {
            cursor = try testing.allocator.dupe(u8, next);
        } else break;
    }
    return out.toOwnedSlice(testing.allocator);
}

test "getMany: one statement reads a batch by id, in the order asked" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.write(.{ .create = .{ .collection = "users", .id = "u1", .data = "{\"name\":\"ann\"}" } });
    _ = try f.write(.{ .create = .{ .collection = "users", .id = "u2", .data = "{\"name\":\"bob\"}" } });
    _ = try f.write(.{ .update = .{ .collection = "users", .id = "u2", .patch = "{\"age\":3}" } });
    _ = try f.write(.{ .create = .{ .collection = "other", .id = "u3", .data = "{}" } });

    const many = try docs.getMany(&f.store, testing.allocator, "users", &.{ "u2", "missing", "u1", "u2", "u3" }, limits);
    defer docs.freeMany(testing.allocator, many);
    try testing.expectEqual(@as(usize, 5), many.len);
    try testing.expectEqualStrings("u2", many[0].?.id);
    try expectJsonEqual("{\"name\":\"bob\",\"age\":3}", many[0].?.data);
    try testing.expectEqual(@as(i64, 2), many[0].?.version);
    try testing.expect(many[1] == null);
    try testing.expectEqualStrings("u1", many[2].?.id);
    // Given twice: at both places, each its own copy.
    try testing.expectEqualStrings("u2", many[3].?.id);
    try testing.expect(many[3].?.data.ptr != many[0].?.data.ptr);
    // Another collection's document is not read.
    try testing.expect(many[4] == null);

    const none = try docs.getMany(&f.store, testing.allocator, "users", &.{}, limits);
    defer docs.freeMany(testing.allocator, none);
    try testing.expectEqual(@as(usize, 0), none.len);

    try testing.expectError(error.InvalidCollection, docs.getMany(&f.store, testing.allocator, "bad name", &.{"u1"}, limits));
    try testing.expectError(error.InvalidDocumentId, docs.getMany(&f.store, testing.allocator, "users", &.{ "u1", "a/b" }, limits));
    const small = docs.Limits{ .max_batch_ids = 2 };
    try testing.expectError(error.TooManyIds, docs.getMany(&f.store, testing.allocator, "users", &.{ "u1", "u2", "u3" }, small));

    // The batch is a primary-key search.
    const plan = try queryPlan(&f, "SELECT id FROM documents WHERE collection = 'users' AND id IN ('u1', 'u2')");
    defer testing.allocator.free(plan);
    testing.expect(std.mem.find(u8, plan, "PRIMARY KEY") != null) catch |err| {
        std.debug.print("plan:\n{s}", .{plan});
        return err;
    };
}

fn includedIds(included: []const docs.Included, collection: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (included) |group| {
        if (!std.mem.eql(u8, group.collection, collection)) continue;
        for (group.documents, 0..) |document, index| {
            if (index != 0) try out.append(testing.allocator, ',');
            try out.appendSlice(testing.allocator, document.id);
        }
    }
    return out.toOwnedSlice(testing.allocator);
}

fn seedPosts(f: *Fixture) !void {
    const rows = [_][3][]const u8{
        .{ "users", "u1", "{\"name\":\"ann\"}" },
        .{ "users", "u2", "{\"name\":\"bob\"}" },
        .{ "tags", "t1", "{\"label\":\"zig\"}" },
        .{ "tags", "t2", "{\"label\":\"sql\"}" },
        .{ "posts", "p1", "{\"n\":1,\"authorId\":\"u1\",\"tagIds\":[\"t1\",\"t2\"],\"meta\":{\"editorId\":\"u2\"}}" },
        .{ "posts", "p2", "{\"n\":2,\"authorId\":\"u1\",\"tagIds\":[\"t2\",\"gone\",7,\"a/b\"]}" },
        .{ "posts", "p3", "{\"n\":3,\"authorId\":\"missing\",\"tagIds\":\"t1\"}" },
        .{ "posts", "p4", "{\"n\":4,\"authorId\":42}" },
    };
    for (rows) |row| _ = try f.write(.{ .create = .{ .collection = row[0], .id = row[1], .data = row[2] } });
}

test "include: referenced documents beside the page, each once, dangling ids absent" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedPosts(&f);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const spec = try docs.parseQuery(arena.allocator(),
        \\{"orderBy":"n","include":[{"field":"authorId","from":"users"},{"field":"tagIds","from":"tags"},{"field":"meta.editorId","from":"users"}]}
    , limits);
    var page = try docs.query(&f.store, testing.allocator, "posts", spec, limits);
    defer page.deinit();
    try testing.expectEqual(@as(usize, 4), page.documents.len);
    // The page is as stored: nothing merged into it.
    try expectJsonEqual("{\"n\":1,\"authorId\":\"u1\",\"tagIds\":[\"t1\",\"t2\"],\"meta\":{\"editorId\":\"u2\"}}", page.documents[0].data);
    try testing.expectEqual(@as(usize, 2), page.included.len);
    const users = try includedIds(page.included, "users");
    defer testing.allocator.free(users);
    // u1 is named by three posts and appears once; "missing" does not exist.
    try testing.expectEqualStrings("u1,u2", users);
    const tags = try includedIds(page.included, "tags");
    defer testing.allocator.free(tags);
    try testing.expectEqualStrings("t1,t2", tags);

    // A page without includes has none.
    var plain = try docs.query(&f.store, testing.allocator, "posts", .{ .limit = 1 }, limits);
    defer plain.deinit();
    try testing.expectEqual(@as(usize, 0), plain.included.len);

    // get with includes.
    var resolved = (try docs.getIncluding(&f.store, testing.allocator, "posts", "p1", &.{.{ .field = "tagIds", .from = "tags" }}, limits)).?;
    defer resolved.deinit();
    try testing.expectEqualStrings("p1", resolved.document.id);
    const one = try includedIds(resolved.included, "tags");
    defer testing.allocator.free(one);
    try testing.expectEqualStrings("t1,t2", one);
    try testing.expect(try docs.getIncluding(&f.store, testing.allocator, "posts", "nope", &.{.{ .field = "tagIds", .from = "tags" }}, limits) == null);

    // A batch with includes.
    var many = try docs.getManyIncluding(&f.store, testing.allocator, "posts", &.{ "p3", "nope", "p2" }, &.{.{ .field = "tagIds", .from = "tags" }}, limits);
    defer many.deinit();
    try testing.expectEqualStrings("p3", many.documents[0].?.id);
    try testing.expect(many.documents[1] == null);
    const batch_tags = try includedIds(many.included, "tags");
    defer testing.allocator.free(batch_tags);
    try testing.expectEqualStrings("t1,t2", batch_tags);

    // The read transaction ended: a write goes through.
    _ = try f.write(.{ .create = .{ .collection = "users", .id = "u3", .data = "{}" } });

    // Inside a transaction, includes see its writes.
    {
        var tx = try f.store.beginTransaction();
        defer tx.rollback() catch {};
        _ = try docs.writeIn(&tx, .{ .create = .{ .collection = "users", .id = "missing", .data = "{}" } }, limits);
        var in_tx = try docs.query(&f.store, testing.allocator, "posts", .{ .filters = &.{.{ .field = "n", .op = .eq, .value = .{ .integer = 3 } }}, .include = &.{.{ .field = "authorId", .from = "users" }} }, limits);
        defer in_tx.deinit();
        const seen = try includedIds(in_tx.included, "users");
        defer testing.allocator.free(seen);
        try testing.expectEqualStrings("missing", seen);
    }
}

test "include: bounds and validation" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedPosts(&f);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "{\"include\":{}}",
        "{\"include\":[{\"field\":\"authorId\",\"from\":\"users\",\"as\":\"x\"}]}",
        "{\"include\":[1,2,3,4,5]}",
    }) |json| try testing.expectError(error.InvalidQuery, docs.parseQuery(a, json, limits));
    try testing.expectError(error.InvalidField, docs.parseQuery(a, "{\"include\":[{\"field\":\"a b\",\"from\":\"users\"}]}", limits));
    try testing.expectError(error.InvalidCollection, docs.parseQuery(a, "{\"include\":[{\"field\":\"authorId\",\"from\":\"bad name\"}]}", limits));

    const param = try docs.parseIncludeParam(a, "authorId:users,tagIds:tags", limits);
    try testing.expectEqual(@as(usize, 2), param.len);
    try testing.expectEqualStrings("tags", param[1].from);
    // Without a collection: the declared link's target, filled in later.
    const bare = try docs.parseIncludeParam(a, "authorId", limits);
    try testing.expectEqualStrings("", bare[0].from);
    try testing.expectError(error.InvalidCollection, docs.parseIncludeParam(a, "authorId:", limits));
    const no_from = try docs.parseQuery(a, "{\"include\":[{\"field\":\"authorId\"}]}", limits);
    try testing.expectEqualStrings("", no_from.include[0].from);
    try testing.expectError(error.InvalidCollection, docs.parseQuery(a, "{\"include\":[{\"field\":\"authorId\",\"from\":\"\"}]}", limits));
    // An unresolved include is not read.
    try testing.expectError(error.InvalidCollection, docs.query(&f.store, testing.allocator, "posts", no_from, limits));

    // More distinct ids than allowed fail; ids read in several batches when
    // there are more than one batch holds.
    const tight = docs.Limits{ .max_included_ids = 2 };
    try testing.expectError(error.TooManyIds, docs.query(&f.store, testing.allocator, "posts", .{ .include = &.{.{ .field = "tagIds", .from = "tags" }} }, tight));
    const batched = docs.Limits{ .max_batch_ids = 1 };
    var page = try docs.query(&f.store, testing.allocator, "posts", .{ .include = &.{.{ .field = "tagIds", .from = "tags" }} }, batched);
    defer page.deinit();
    const tags = try includedIds(page.included, "tags");
    defer testing.allocator.free(tags);
    try testing.expectEqualStrings("t1,t2", tags);
}

test "links: restrict refuses to delete a referenced document, by string or array field" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedPosts(&f);
    {
        var tx = try f.store.beginTransaction();
        try docs.ensureLink(&tx, "posts", "authorId", "users", .restrict, limits);
        try docs.ensureLink(&tx, "posts", "tagIds", "tags", .restrict, limits);
        try docs.ensureLink(&tx, "posts", "meta.editorId", "users", .ignore, limits);
        try tx.commit();
    }
    const links = try docs.listLinks(&f.store, testing.allocator, "posts");
    defer docs.freeLinks(testing.allocator, links);
    try testing.expectEqual(@as(usize, 3), links.len);
    try testing.expectEqualStrings("authorId", links[0].field);
    try testing.expectEqual(docs.OnDelete.restrict, links[0].on_delete);
    try testing.expectEqualStrings("meta.editorId", links[1].field);
    // Declaring a link declares the field's index.
    const indexes = try docs.listIndexes(&f.store, testing.allocator, "posts");
    defer docs.freeStrings(testing.allocator, indexes);
    try testing.expectEqual(@as(usize, 3), indexes.len);

    // u1 is the author of p1 and p2; t2 is in the tagIds arrays of p1 and
    // p2.
    try testing.expectError(error.Referenced, f.write(.{ .delete = .{ .collection = "users", .id = "u1" } }));
    var reference = (try docs.referencedBy(&f.store, testing.allocator, "users", "u1", limits)).?;
    defer reference.deinit(testing.allocator);
    try testing.expectEqualStrings("posts", reference.collection);
    try testing.expectEqualStrings("authorId", reference.field);
    try testing.expectEqualStrings("p1", reference.id);
    try testing.expectError(error.Referenced, f.write(.{ .delete = .{ .collection = "tags", .id = "t2" } }));
    // u2 is only an editor, through an `ignore` link.
    _ = (try f.write(.{ .delete = .{ .collection = "users", .id = "u2" } })).?;

    // In a transaction the refusal leaves the transaction usable; writes
    // that remove the reference let the delete through.
    {
        var tx = try f.store.beginTransaction();
        try testing.expectError(error.Referenced, docs.writeIn(&tx, .{ .delete = .{ .collection = "tags", .id = "t2" } }, limits));
        _ = try docs.writeIn(&tx, .{ .update = .{ .collection = "posts", .id = "p1", .patch = "{\"tagIds\":[\"t1\"]}" } }, limits);
        _ = try docs.writeIn(&tx, .{ .update = .{ .collection = "posts", .id = "p2", .patch = "{\"tagIds\":[]}" } }, limits);
        _ = (try docs.writeIn(&tx, .{ .delete = .{ .collection = "tags", .id = "t2" } }, limits)).?;
        try tx.commit();
    }
    try testing.expect(try docs.get(&f.store, testing.allocator, "tags", "t2", limits) == null);

    // A document that refers to itself can be deleted.
    {
        var tx = try f.store.beginTransaction();
        try docs.ensureLink(&tx, "posts", "parentId", "posts", .restrict, limits);
        try tx.commit();
    }
    _ = try f.write(.{ .create = .{ .collection = "posts", .id = "p9", .data = "{\"parentId\":\"p9\"}" } });
    _ = (try f.write(.{ .delete = .{ .collection = "posts", .id = "p9" } })).?;

    // The string check is an index search.
    const plan = try queryPlan(&f, "SELECT id FROM documents WHERE collection = 'posts' AND json_extract(data, '$.authorId') = 'u1'");
    defer testing.allocator.free(plan);
    testing.expect(std.mem.find(u8, plan, "docidx:posts:authorId") != null) catch |err| {
        std.debug.print("plan:\n{s}", .{plan});
        return err;
    };

    // Dropping the link lifts the rule; the index stays.
    {
        var tx = try f.store.beginTransaction();
        try testing.expect(try docs.dropLink(&tx, "posts", "authorId", limits));
        try testing.expect(!try docs.dropLink(&tx, "posts", "authorId", limits));
        try tx.commit();
    }
    _ = (try f.write(.{ .delete = .{ .collection = "users", .id = "u1" } })).?;

    // Changing the rule replaces it.
    {
        var tx = try f.store.beginTransaction();
        try docs.ensureLink(&tx, "posts", "tagIds", "tags", .ignore, limits);
        try tx.commit();
    }
    _ = (try f.write(.{ .delete = .{ .collection = "tags", .id = "t1" } })).?;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.InvalidCollection, blk: {
        var tx = try f.store.beginTransaction();
        defer tx.rollback() catch {};
        break :blk docs.ensureLink(&tx, "posts", "x", "bad name", .restrict, limits);
    });
}

test "links: an include without from uses the declared link's target" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedPosts(&f);
    {
        var tx = try f.store.beginTransaction();
        try docs.ensureLink(&tx, "posts", "authorId", "users", .ignore, limits);
        try tx.commit();
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const filled = try docs.linkedIncludes(&f.store, a, "posts", &.{ .{ .field = "authorId", .from = "" }, .{ .field = "tagIds", .from = "tags" } });
    try testing.expectEqualStrings("users", filled[0].from);
    try testing.expectEqualStrings("tags", filled[1].from);
    try testing.expectError(error.UnknownLink, docs.linkedIncludes(&f.store, a, "posts", &.{.{ .field = "tagIds", .from = "" }}));
    var page = try docs.query(&f.store, testing.allocator, "posts", .{ .include = filled[0..1] }, limits);
    defer page.deinit();
    const users = try includedIds(page.included, "users");
    defer testing.allocator.free(users);
    try testing.expectEqualStrings("u1", users);
}

test "links: a database from before links is migrated" {
    var f = try Fixture.init();
    defer f.deinit();
    {
        // As the previous schema version left it.
        var locked = try f.store.lockConnection();
        defer locked.release();
        try locked.conn.exec("DROP TABLE document_links; DELETE FROM kvstore_internal_schema WHERE version IN (3, 4);");
    }
    f.store.close();
    f.store = try kv.Store.open(testing.allocator, f.path, &.{});
    var tx = try f.store.beginTransaction();
    try docs.ensureLink(&tx, "posts", "authorId", "users", .restrict, limits);
    try docs.ensureLink(&tx, "posts", "tagIds", "tags", .nullify, limits);
    try tx.commit();
    const links = try docs.listLinks(&f.store, testing.allocator, "posts");
    defer docs.freeLinks(testing.allocator, links);
    try testing.expectEqual(docs.OnDelete.restrict, links[0].on_delete);
    try testing.expectEqual(docs.OnDelete.nullify, links[1].on_delete);
}

test "links: schema version 4 keeps the links declared under version 3" {
    var f = try Fixture.init();
    defer f.deinit();
    {
        // Version 3's table, with a link in it.
        var locked = try f.store.lockConnection();
        defer locked.release();
        try locked.conn.exec("DROP TABLE document_links; DELETE FROM kvstore_internal_schema WHERE version = 4;");
        try locked.conn.exec(docs.links_schema_sql);
        try locked.conn.exec("INSERT INTO document_links VALUES ('posts', 'authorId', 'users', 'restrict');");
    }
    f.store.close();
    f.store = try kv.Store.open(testing.allocator, f.path, &.{});
    const links = try docs.listLinks(&f.store, testing.allocator, "posts");
    defer docs.freeLinks(testing.allocator, links);
    try testing.expectEqual(@as(usize, 1), links.len);
    try testing.expectEqual(docs.OnDelete.restrict, links[0].on_delete);
    var tx = try f.store.beginTransaction();
    try docs.ensureLink(&tx, "comments", "postId", "posts", .cascade, limits);
    try tx.commit();
}

fn declare(f: *Fixture, collection: []const u8, field: []const u8, target: []const u8, on_delete: docs.OnDelete) !void {
    var tx = try f.store.beginTransaction();
    errdefer tx.rollback() catch {};
    try docs.ensureLink(&tx, collection, field, target, on_delete, limits);
    try tx.commit();
}

/// The outbox's event ids, in order, joined by spaces.
fn outboxIds(f: *Fixture) ![]u8 {
    var locked = try f.store.lockConnection();
    defer locked.release();
    const statement = try locked.conn.prepare("SELECT event_id FROM outbox ORDER BY rowid;");
    defer statement.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    while (try statement.next()) {
        if (out.items.len != 0) try out.append(testing.allocator, ' ');
        try out.appendSlice(testing.allocator, statement.readText(0) orelse "");
    }
    return out.toOwnedSlice(testing.allocator);
}

/// The link event the outbox holds under `event_id`.
fn outboxEvent(f: *Fixture, arena: std.mem.Allocator, event_id: []const u8) !docs.LinkEvent {
    const record = (try f.store.getOutboxEvent(arena, event_id)) orelse return error.TestExpectedEvent;
    try testing.expectEqualStrings(docs.link_actions_destination, record.destination);
    try testing.expectEqualStrings(docs.link_actions_event_type, record.event_type);
    const event = try docs.LinkEvent.parse(arena, record.payload);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}/{s}", .{ event.collection, event.id }), record.aggregate_id);
    return event;
}

fn exists(f: *Fixture, collection: []const u8, id: []const u8) !bool {
    var document = (try docs.get(&f.store, testing.allocator, collection, id, limits)) orelse return false;
    document.deinit();
    return true;
}

fn runBatch(f: *Fixture, event: docs.LinkEvent, max_writes: usize) !docs.LinkBatch {
    var tx = try f.store.beginTransaction();
    errdefer tx.rollback() catch {};
    const batch = try docs.applyLinkActions(&tx, event, max_writes, limits);
    try tx.commit();
    return batch;
}

test "link actions: a cascade may not reach a collection a restrict link protects" {
    var f = try Fixture.init();
    defer f.deinit();
    try declare(&f, "comments", "postId", "posts", .cascade);
    try declare(&f, "posts", "tagIds", "tags", .nullify);
    // Deleting a post deletes comments; comments may not be protected.
    try testing.expectError(error.LinkConflict, declare(&f, "likes", "commentId", "comments", .restrict));
    // The other order, and through a chain: users -> posts -> comments.
    try declare(&f, "likes", "postId", "posts", .restrict);
    try testing.expectError(error.LinkConflict, declare(&f, "posts", "authorId", "users", .cascade));
    // A refused declaration changes nothing.
    const links = try docs.listLinks(&f.store, testing.allocator, "posts");
    defer docs.freeLinks(testing.allocator, links);
    try testing.expectEqual(@as(usize, 1), links.len);
    try testing.expectEqualStrings("tagIds", links[0].field);
    // nullify does not delete, so it may meet restrict.
    try declare(&f, "posts", "editorId", "users", .nullify);
    try declare(&f, "audit", "userId", "users", .restrict);
}

test "link actions: a delete enqueues its event; batches nullify and cascade, bounded, and continue" {
    var f = try Fixture.init();
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = [_][3][]const u8{
        .{ "users", "u1", "{}" },
        .{ "tags", "t1", "{}" },
        .{ "tags", "t2", "{}" },
        .{ "posts", "p1", "{\"tagIds\":[\"t1\",\"t2\"],\"meta\":{\"editorId\":\"u1\"}}" },
        .{ "posts", "p2", "{\"tagIds\":[\"t2\",7,true,null,{\"a\":[1]},\"t2x\",\"t2\"]}" },
        .{ "posts", "p3", "{\"tagIds\":\"t2\"}" },
        .{ "comments", "c1", "{\"postId\":\"p1\"}" },
        .{ "comments", "c2", "{\"postId\":\"p1\"}" },
        .{ "comments", "c3", "{\"postId\":\"p2\"}" },
        .{ "replies", "r1", "{\"commentId\":\"c1\"}" },
    };
    for (rows) |row| _ = try f.write(.{ .create = .{ .collection = row[0], .id = row[1], .data = row[2] } });
    try declare(&f, "posts", "tagIds", "tags", .nullify);
    try declare(&f, "posts", "meta.editorId", "users", .nullify);
    try declare(&f, "comments", "postId", "posts", .cascade);
    try declare(&f, "replies", "commentId", "comments", .cascade);

    // Without an outbox tenant the work could not be queued: refused.
    try testing.expectError(error.LinkActionsUnavailable, f.write(.{ .delete = .{ .collection = "tags", .id = "t2" } }));
    try testing.expect(try exists(&f, "tags", "t2"));
    f.store.link_outbox_tenant = "acme";

    // A rolled-back delete leaves no event; a collection without such
    // links gets none.
    {
        var tx = try f.store.beginTransaction();
        _ = try docs.writeIn(&tx, .{ .delete = .{ .collection = "tags", .id = "t2" } }, limits);
        try tx.rollback();
    }
    _ = try f.write(.{ .delete = .{ .collection = "replies", .id = "nothing" } });
    {
        const ids = try outboxIds(&f);
        defer testing.allocator.free(ids);
        try testing.expectEqualStrings("", ids);
    }

    const deleted = (try f.write(.{ .delete = .{ .collection = "tags", .id = "t2" } })).?;
    var buffer: [64]u8 = undefined;
    const first_id = try (docs.LinkEvent{ .collection = "tags", .id = "t2", .seq = deleted.seq }).eventId(&buffer);
    const event = try outboxEvent(&f, arena, first_id);
    try testing.expectEqualStrings("tags", event.collection);
    try testing.expectEqualStrings("t2", event.id);
    try testing.expectEqual(deleted.seq, event.seq);
    try testing.expectEqual(@as(u32, 0), event.part);

    // Three posts refer to t2; two per batch.
    const head = try docs.headSeq(&f.store);
    const first = try runBatch(&f, event, 2);
    try testing.expectEqual(@as(usize, 2), first.nullified);
    try testing.expect(first.more);
    const next = try outboxEvent(&f, arena, try (docs.LinkEvent{ .collection = "tags", .id = "t2", .seq = deleted.seq, .part = 1 }).eventId(&buffer));
    try testing.expectEqual(@as(u32, 1), next.part);
    const second = try runBatch(&f, next, 2);
    try testing.expectEqual(@as(usize, 1), second.nullified);
    try testing.expect(!second.more);
    // The array loses every t2 and keeps its other values and their types;
    // the string becomes null. Each is a versioned update in the feed.
    try f.expectData("posts", "p1", "{\"tagIds\":[\"t1\"],\"meta\":{\"editorId\":\"u1\"}}", 2);
    try f.expectData("posts", "p2", "{\"tagIds\":[7,true,null,{\"a\":[1]},\"t2x\"]}", 2);
    try f.expectData("posts", "p3", "{\"tagIds\":null}", 2);
    try testing.expectEqual(head + 3, try docs.headSeq(&f.store));
    // Run again: nothing more to do.
    const again = try runBatch(&f, event, 10);
    try testing.expectEqual(@as(usize, 0), again.nullified);
    try testing.expect(!again.more);

    // A dotted field.
    const user = (try f.write(.{ .delete = .{ .collection = "users", .id = "u1" } })).?;
    _ = try runBatch(&f, .{ .collection = "users", .id = "u1", .seq = user.seq }, 10);
    try f.expectData("posts", "p1", "{\"tagIds\":[\"t1\"],\"meta\":{\"editorId\":null}}", 3);

    // Cascade: p1's comments go, and c1's delete queues its own event,
    // whose batch removes r1.
    const post = (try f.write(.{ .delete = .{ .collection = "posts", .id = "p1" } })).?;
    const cascade = try runBatch(&f, .{ .collection = "posts", .id = "p1", .seq = post.seq }, 10);
    try testing.expectEqual(@as(usize, 2), cascade.deleted);
    try testing.expect(!cascade.more);
    try testing.expect(!try exists(&f, "comments", "c1"));
    try testing.expect(try exists(&f, "comments", "c3"));
    try testing.expect(try exists(&f, "replies", "r1"));
    const ids = try outboxIds(&f);
    defer testing.allocator.free(ids);
    // The events of c1 and c2, deleted by the cascade.
    var chained: ?docs.LinkEvent = null;
    var it = std.mem.splitScalar(u8, ids, ' ');
    while (it.next()) |id| {
        const candidate = try outboxEvent(&f, arena, id);
        if (std.mem.eql(u8, candidate.collection, "comments") and std.mem.eql(u8, candidate.id, "c1")) chained = candidate;
    }
    const tail = try runBatch(&f, chained.?, 10);
    try testing.expectEqual(@as(usize, 1), tail.deleted);
    try testing.expect(!try exists(&f, "replies", "r1"));

    // A target created again before its batch: the references are valid
    // again and nothing is done.
    const tag = (try f.write(.{ .delete = .{ .collection = "tags", .id = "t1" } })).?;
    _ = try f.write(.{ .create = .{ .collection = "tags", .id = "t1", .data = "{}" } });
    const recreated = try runBatch(&f, .{ .collection = "tags", .id = "t1", .seq = tag.seq }, 10);
    try testing.expect(recreated.recreated);
    try f.expectData("posts", "p2", "{\"tagIds\":[7,true,null,{\"a\":[1]},\"t2x\"]}", 2);
}

test "queries: keyset pagination returns every row once in order" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedNumbers(&f);
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{}", "id0,id1,id2,id3,id4,id5,id6,id7,id8,id9,nn1,nn2" },
        .{ "{\"orderBy\":\"n\"}", "nn1,nn2,id0,id1,id2,id3,id4,id5,id6,id7,id8,id9" },
        .{ "{\"orderBy\":[\"n\",\"desc\"]}", "id9,id8,id7,id6,id5,id4,id3,id2,id1,id0,nn2,nn1" },
        .{ "{\"orderBy\":\"odd\"}", "nn2,id0,id2,id4,id6,id8,nn1,id1,id3,id5,id7,id9" },
    };
    for (cases) |case| {
        for ([_]usize{ 1, 2, 5, 20 }) |page_size| {
            const ids = try collectAllPages(&f, case[0], page_size);
            defer testing.allocator.free(ids);
            testing.expectEqualStrings(case[1], ids) catch |err| {
                std.debug.print("spec {s}, page size {d}\n", .{ case[0], page_size });
                return err;
            };
        }
    }

    // A cursor continues only the query that produced it.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var page = try docs.query(&f.store, testing.allocator, "nums", .{ .order = .{ .field = "n" }, .limit = 2 }, limits);
    defer page.deinit();
    try testing.expectError(error.InvalidCursor, docs.query(&f.store, testing.allocator, "nums", .{ .order = .{ .field = "n", .direction = .desc }, .cursor = page.cursor.? }, limits));
    try testing.expectError(error.InvalidCursor, docs.query(&f.store, testing.allocator, "nums", .{ .cursor = "!!!" }, limits));
}

fn queryPlan(f: *Fixture, sql: []const u8) ![]u8 {
    var locked = try f.store.lockConnection();
    defer locked.release();
    const explain = try std.fmt.allocPrint(testing.allocator, "EXPLAIN QUERY PLAN {s}", .{sql});
    defer testing.allocator.free(explain);
    const statement = try locked.conn.prepare(explain);
    defer statement.deinit();
    var out: std.ArrayList(u8) = .empty;
    while (try statement.next()) {
        try out.appendSlice(testing.allocator, statement.readText(3) orelse "");
        try out.append(testing.allocator, '\n');
    }
    return out.toOwnedSlice(testing.allocator);
}

test "indexes: the query builder's expression matches the index definition" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedNumbers(&f);
    {
        var tx = try f.store.beginTransaction();
        try docs.ensureIndex(&tx, "nums", "meta.rank", limits);
        try docs.ensureIndex(&tx, "nums", "meta.rank", limits);
        try tx.commit();
    }
    const fields = try docs.listIndexes(&f.store, testing.allocator, "nums");
    defer docs.freeStrings(testing.allocator, fields);
    try testing.expectEqual(@as(usize, 1), fields.len);
    try testing.expectEqualStrings("meta.rank", fields[0]);

    // Build the same statement text the query builder emits.
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(testing.allocator);
    try sql.appendSlice(testing.allocator, "SELECT id FROM documents WHERE collection = 'nums' AND ");
    try docs.writeFieldExpression(&sql, testing.allocator, "meta.rank");
    try sql.appendSlice(testing.allocator, " > 3 ORDER BY ");
    try docs.writeFieldExpression(&sql, testing.allocator, "meta.rank");
    const plan = try queryPlan(&f, sql.items);
    defer testing.allocator.free(plan);
    testing.expect(std.mem.find(u8, plan, "docidx:nums:meta.rank") != null) catch |err| {
        std.debug.print("plan:\n{s}", .{plan});
        return err;
    };
    try expectIds(&f, "{\"where\":[[\"meta.rank\",\">\",7]],\"orderBy\":\"meta.rank\"}", "id2,id1,id0");

    const strict = docs.Limits{ .require_indexes = true };
    const ids = try queryIds(&f, "{\"where\":[[\"meta.rank\",\">\",8]]}", strict);
    defer testing.allocator.free(ids);
    try testing.expectEqualStrings("id0,id1", ids);
    try testing.expectError(error.IndexRequired, queryIds(&f, "{\"where\":[[\"n\",\">\",1]]}", strict));
    {
        var tx = try f.store.beginTransaction();
        try testing.expect(try docs.dropIndex(&tx, "nums", "meta.rank", limits));
        try testing.expect(!try docs.dropIndex(&tx, "nums", "meta.rank", limits));
        try tx.commit();
    }
    try testing.expectError(error.IndexRequired, queryIds(&f, "{\"where\":[[\"meta.rank\",\">\",8]]}", strict));
}

test "queries: the step budget stops a scan instead of letting it run long" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedNumbers(&f);
    {
        var tx = try f.store.beginTransaction();
        for (0..400) |i| {
            var id_buffer: [16]u8 = undefined;
            _ = try docs.writeIn(&tx, .{ .create = .{ .collection = "nums", .id = try std.fmt.bufPrint(&id_buffer, "bulk{d}", .{i}), .data = "{\"n\":-1}" } }, limits);
        }
        try tx.commit();
    }
    const tight = docs.Limits{ .max_query_steps = 1_500 };
    try testing.expectError(error.QueryTooExpensive, queryIds(&f, "{\"where\":[[\"n\",\">\",100]],\"orderBy\":\"meta.rank\"}", tight));
    // The handler is removed afterwards: an ordinary query still works.
    try expectIds(&f, "{\"where\":[[\"n\",\"==\",3]]}", "id3");
}

test "retention: pruning respects cursors, reports laggards, and truncation is explicit" {
    var f = try Fixture.init();
    defer f.deinit();
    for (0..20) |i| {
        var id_buffer: [8]u8 = undefined;
        _ = try f.write(.{ .set = .{ .collection = "c", .id = try std.fmt.bufPrint(&id_buffer, "{d}", .{i % 5}), .data = "{}" } });
    }
    {
        var tx = try f.store.beginTransaction();
        try docs.setCursor(&tx, "slow", 5);
        try docs.setCursor(&tx, "fast", 18);
        try tx.commit();
    }
    // Keep 4 rows, but the slow consumer still needs everything after 5.
    var result = try docs.prune(&f.store, .{ .max_age_ms = null, .max_rows = 4, .hard_max_rows = 100 }, 0);
    try testing.expectEqual(@as(usize, 5), result.deleted);
    try testing.expectEqual(@as(i64, 5), result.pruned_through);
    try testing.expectEqual(@as(usize, 0), result.lagging_consumers);
    try testing.expectError(error.ChangeFeedTruncated, docs.changesSince(&f.store, testing.allocator, 4, 10));
    var page = try docs.changesSince(&f.store, testing.allocator, 5, 100);
    try testing.expectEqual(@as(usize, 15), page.changes.len);
    page.deinit();

    // Past the hard limit the slow consumer is not waited for.
    result = try docs.prune(&f.store, .{ .max_age_ms = null, .max_rows = 4, .hard_max_rows = 10 }, 0);
    try testing.expectEqual(@as(i64, 10), result.pruned_through);
    try testing.expectEqual(@as(usize, 1), result.lagging_consumers);
    try testing.expectError(error.ChangeFeedTruncated, docs.changesSince(&f.store, testing.allocator, 5, 10));

    // Batches bound one call; head never moves backwards.
    {
        var tx = try f.store.beginTransaction();
        try testing.expect(try docs.deleteCursor(&tx, "slow"));
        try tx.commit();
    }
    result = try docs.prune(&f.store, .{ .max_age_ms = null, .max_rows = 0, .batch = 3 }, 0);
    try testing.expectEqual(@as(usize, 3), result.deleted);
    try testing.expectEqual(@as(i64, 13), result.pruned_through);
    result = try docs.prune(&f.store, .{ .max_age_ms = null, .max_rows = 0 }, 0);
    try testing.expectEqual(@as(i64, 18), result.pruned_through);
    try testing.expectEqual(@as(i64, 20), try docs.headSeq(&f.store));

    // Age-based retention.
    result = try docs.prune(&f.store, .{ .max_age_ms = 1, .max_rows = null }, std.math.maxInt(i32) * @as(i64, 1000));
    try testing.expectEqual(@as(i64, 18), result.pruned_through);
    {
        var tx = try f.store.beginTransaction();
        _ = try docs.deleteCursor(&tx, "fast");
        try tx.commit();
    }
    result = try docs.prune(&f.store, .{ .max_age_ms = 1, .max_rows = null }, std.math.maxInt(i32) * @as(i64, 1000));
    try testing.expectEqual(@as(i64, 20), result.pruned_through);
    page = try docs.changesSince(&f.store, testing.allocator, 20, 10);
    try testing.expectEqual(@as(usize, 0), page.changes.len);
    try testing.expectEqual(@as(i64, 20), page.head);
    page.deinit();
}
