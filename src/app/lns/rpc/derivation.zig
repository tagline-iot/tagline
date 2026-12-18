//! Where PBKDF2 runs. `SecretHash.derive` takes hundreds of milliseconds
//! at the default iteration count; running it on the loop thread stalls
//! every connection, so the server runs it on libuv's thread pool with a
//! bounded number in flight. OCaml `lib/lns_rpc/derivation.ml`.

const std = @import("std");
const c = @import("uv_c");

/// One CPU-bound job. `work` runs off the loop thread: it must be pure (no
/// loop, store or shared mutable state). `complete` then runs on the loop
/// thread. Embed it and recover the owner with `@fieldParentPtr`.
pub const Job = struct {
    work: *const fn (*Job) void,
    complete: *const fn (*Job) void,
    req: c.uv_work_t = undefined,
    next: ?*Job = null,
};

pub const Derivation = union(enum) {
    /// Run in the caller: `complete` has run before `run` returns. For
    /// tests and tools.
    @"inline",
    pool: *Pool,

    pub fn run(self: Derivation, job: *Job) void {
        switch (self) {
            .@"inline" => {
                job.work(job);
                job.complete(job);
            },
            .pool => |p| p.submit(job),
        }
    }
};

/// OCaml `on_domains ~max_parallel`: at most `max_parallel` jobs on the
/// thread pool; the rest wait in FIFO order (`Eio.Semaphore`).
pub const Pool = struct {
    loop: *c.uv_loop_t,
    max_parallel: usize,
    running: usize = 0,
    head: ?*Job = null,
    tail: ?*Job = null,

    /// `error.InvalidArgument` when `max_parallel` is not positive.
    pub fn init(loop: *c.uv_loop_t, max_parallel: usize) error{InvalidArgument}!Pool {
        if (max_parallel == 0) return error.InvalidArgument;
        return .{ .loop = loop, .max_parallel = max_parallel };
    }

    pub fn derivation(self: *Pool) Derivation {
        return .{ .pool = self };
    }

    fn submit(self: *Pool, job: *Job) void {
        job.next = null;
        if (self.running < self.max_parallel) return self.start(job);
        if (self.tail) |t| t.next = job else self.head = job;
        self.tail = job;
    }

    fn start(self: *Pool, job: *Job) void {
        self.running += 1;
        job.req.data = self;
        if (c.uv_queue_work(self.loop, &job.req, onWork, onAfter) != 0) {
            // Cannot happen with valid callbacks; keep the contract anyway.
            job.work(job);
            self.finished(job);
        }
    }

    fn onWork(req: [*c]c.uv_work_t) callconv(.c) void {
        const job: *Job = @fieldParentPtr("req", @as(*c.uv_work_t, req));
        job.work(job);
    }

    fn onAfter(req: [*c]c.uv_work_t, _: c_int) callconv(.c) void {
        const job: *Job = @fieldParentPtr("req", @as(*c.uv_work_t, req));
        const self: *Pool = @ptrCast(@alignCast(job.req.data));
        self.finished(job);
    }

    fn finished(self: *Pool, job: *Job) void {
        self.running -= 1;
        if (self.head) |next| {
            self.head = next.next;
            if (self.head == null) self.tail = null;
            self.start(next);
        }
        job.complete(job);
    }
};

// PORT STATUS
// source: lib/lns_rpc/derivation.ml (+ .mli)
// todos: 0    confidence: medium
// note: `{ run : (unit -> string) -> string }` → `Job{work, complete}`;
//       domains + semaphore → `uv_queue_work` with a FIFO bound
