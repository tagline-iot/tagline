//! Compiled modules of the functions that ran recently (ADR-0006 Bundles).
//!
//! Every invocation gets a runtime of its own, so without a cache it parses
//! all files of its function again, which for a web app of a hundred
//! kilobytes takes longer than answering the request. The first invocation
//! records the bytecode of each module it compiles; later ones read it.
//!
//! QuickJS trusts bytecode, so only what this process compiled from a
//! function's own source is ever read: entries are made in memory by
//! `Recording`, never stored or accepted from outside, and are found by
//! comparing the whole source, not just its hash.
//!
//! Safe to use from several threads. In process isolation (ADR-0007) each
//! sandbox process has a cache of its own, and serves one tenant.

const std = @import("std");

pub const Module = struct {
    name: []u8,
    bytecode: []u8,
};

pub const Entry = struct {
    /// `Request.filename`: a module's name is part of its bytecode.
    filename: []u8,
    /// The module that has the handler.
    main: []const u8,
    source: []u8,
    modules: []Module,
    hash: u64,
    bytes: usize,
    last_used: u64,
    /// Invocations reading it, plus one while the cache lists it.
    references: usize,

    fn matches(self: *const Entry, hash: u64, filename: []const u8, source: []const u8) bool {
        return self.hash == hash and std.mem.eql(u8, self.filename, filename) and std.mem.eql(u8, self.source, source);
    }

    pub fn find(self: *const Entry, name: []const u8) ?[]const u8 {
        for (self.modules) |module| if (std.mem.eql(u8, module.name, name)) return module.bytecode;
        return null;
    }
};

/// The modules an invocation compiled, on its own thread.
pub const Recording = struct {
    cache: *ModuleCache,
    /// Modules are added when they are compiled, which for the main one is
    /// after everything it imports.
    modules: std.ArrayList(Module) = .empty,
    /// A module could not be recorded: the entry would be incomplete.
    failed: bool = false,

    pub fn add(self: *Recording, name: []const u8, bytecode: []const u8) void {
        if (self.failed) return;
        self.append(name, bytecode) catch {
            self.failed = true;
        };
    }

    fn append(self: *Recording, name: []const u8, bytecode: []const u8) !void {
        const allocator = self.cache.allocator;
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        const owned_bytecode = try allocator.dupe(u8, bytecode);
        errdefer allocator.free(owned_bytecode);
        try self.modules.append(allocator, .{ .name = owned_name, .bytecode = owned_bytecode });
    }

    pub fn deinit(self: *Recording) void {
        freeModules(self.cache.allocator, self.modules.items);
        self.modules.deinit(self.cache.allocator);
    }
};

pub const ModuleCache = struct {
    allocator: std.mem.Allocator,
    capacity_bytes: usize,
    mutex: std.atomic.Mutex = .unlocked,
    entries: std.ArrayList(*Entry) = .empty,
    bytes: usize = 0,
    uses: u64 = 0,
    hits: std.atomic.Value(u64) = .init(0),
    misses: std.atomic.Value(u64) = .init(0),

    /// `allocator` must be thread-safe.
    pub fn init(allocator: std.mem.Allocator, capacity_bytes: usize) ModuleCache {
        return .{ .allocator = allocator, .capacity_bytes = capacity_bytes };
    }

    /// No invocation may be using the cache any more.
    pub fn deinit(self: *ModuleCache) void {
        for (self.entries.items) |entry| self.free(entry);
        self.entries.deinit(self.allocator);
    }

    /// The compiled modules of a function, to `release` after use.
    pub fn acquire(self: *ModuleCache, filename: []const u8, source: []const u8) ?*Entry {
        const hash = hashOf(filename, source);
        self.lock();
        defer self.mutex.unlock();
        for (self.entries.items) |entry| {
            if (!entry.matches(hash, filename, source)) continue;
            entry.references += 1;
            self.uses += 1;
            entry.last_used = self.uses;
            _ = self.hits.fetchAdd(1, .monotonic);
            return entry;
        }
        _ = self.misses.fetchAdd(1, .monotonic);
        return null;
    }

    pub fn release(self: *ModuleCache, entry: *Entry) void {
        self.lock();
        defer self.mutex.unlock();
        self.unreference(entry);
    }

    /// Keep what an invocation compiled. Takes the recorded modules.
    pub fn insert(self: *ModuleCache, filename: []const u8, source: []const u8, recording: *Recording) void {
        if (recording.failed or recording.modules.items.len == 0) return;
        // The cache only saves compiling again: an entry another
        // invocation kept first, or one there is no memory for, is not kept.
        self.insertEntry(filename, source, recording) catch |err| switch (err) {
            error.Exists, error.OutOfMemory => {},
        };
    }

    fn insertEntry(self: *ModuleCache, filename: []const u8, source: []const u8, recording: *Recording) !void {
        const allocator = self.allocator;
        var bytes = filename.len + source.len + @sizeOf(Entry);
        for (recording.modules.items) |module| bytes += module.name.len + module.bytecode.len + @sizeOf(Module);
        if (bytes > self.capacity_bytes) return;
        const entry = try allocator.create(Entry);
        errdefer allocator.destroy(entry);
        const owned_filename = try allocator.dupe(u8, filename);
        errdefer allocator.free(owned_filename);
        const owned_source = try allocator.dupe(u8, source);
        errdefer allocator.free(owned_source);
        const hash = hashOf(filename, source);

        self.lock();
        defer self.mutex.unlock();
        // Several invocations may have compiled the same function at once.
        for (self.entries.items) |other| if (other.matches(hash, filename, source)) return error.Exists;
        try self.entries.ensureUnusedCapacity(allocator, 1);
        const modules = try recording.modules.toOwnedSlice(allocator);
        self.uses += 1;
        entry.* = .{ .filename = owned_filename, .main = modules[modules.len - 1].name, .source = owned_source, .modules = modules, .hash = hash, .bytes = bytes, .last_used = self.uses, .references = 1 };
        self.entries.appendAssumeCapacity(entry);
        self.bytes += bytes;
        while (self.bytes > self.capacity_bytes) self.evictOldest();
    }

    /// Caller holds the lock.
    fn evictOldest(self: *ModuleCache) void {
        var oldest: usize = 0;
        for (self.entries.items, 0..) |entry, index| {
            if (entry.last_used < self.entries.items[oldest].last_used) oldest = index;
        }
        const entry = self.entries.swapRemove(oldest);
        self.bytes -= entry.bytes;
        self.unreference(entry);
    }

    fn unreference(self: *ModuleCache, entry: *Entry) void {
        entry.references -= 1;
        if (entry.references == 0) self.free(entry);
    }

    fn free(self: *ModuleCache, entry: *Entry) void {
        freeModules(self.allocator, entry.modules);
        self.allocator.free(entry.modules);
        self.allocator.free(entry.filename);
        self.allocator.free(entry.source);
        self.allocator.destroy(entry);
    }

    fn lock(self: *ModuleCache) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }
};

fn freeModules(allocator: std.mem.Allocator, modules: []const Module) void {
    for (modules) |module| {
        allocator.free(module.name);
        allocator.free(module.bytecode);
    }
}

fn hashOf(filename: []const u8, source: []const u8) u64 {
    return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, filename), source);
}

const testing = std.testing;

fn insertText(cache: *ModuleCache, filename: []const u8, source: []const u8, bytecode: []const u8) void {
    var recording = Recording{ .cache = cache };
    defer recording.deinit();
    recording.add(filename, bytecode);
    cache.insert(filename, source, &recording);
}

test "an entry is found by its whole source and file name, and stays while it is used" {
    var cache = ModuleCache.init(testing.allocator, 1024);
    defer cache.deinit();
    try testing.expect(cache.acquire("a.js", "one") == null);
    insertText(&cache, "a.js", "one", "code");
    insertText(&cache, "a.js", "one", "compiled twice");
    try testing.expectEqual(@as(usize, 1), cache.entries.items.len);
    try testing.expect(cache.acquire("b.js", "one") == null);
    try testing.expect(cache.acquire("a.js", "two") == null);
    const entry = cache.acquire("a.js", "one").?;
    try testing.expectEqualStrings("code", entry.find("a.js").?);
    try testing.expectEqualStrings("a.js", entry.main);
    try testing.expect(entry.find("c.js") == null);

    // Pushed out by newer ones, it is freed when its reader is done.
    insertText(&cache, "b.js", &@as([300]u8, @splat('x')), &@as([300]u8, @splat('y')));
    insertText(&cache, "c.js", &@as([300]u8, @splat('x')), &@as([300]u8, @splat('z')));
    try testing.expect(cache.acquire("a.js", "one") == null);
    try testing.expectEqualStrings("code", entry.find("a.js").?);
    cache.release(entry);
    try testing.expect(cache.bytes <= cache.capacity_bytes);
    // Never larger than the cache itself.
    insertText(&cache, "d.js", &@as([2000]u8, @splat('x')), "y");
    try testing.expect(cache.acquire("d.js", &@as([2000]u8, @splat('x'))) == null);
}
