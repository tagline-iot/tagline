//! Store worker adapter for asynchronous Station router admission.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Admission = @import("../station_admission.zig");
const Server = @import("../station_server.zig");
const Result = @import("../../../lib/result.zig").Result;

pub const Adapter = struct {
    gpa: Allocator,
    store: *Store.Service.Service,

    const Request = struct {
        gpa: Allocator,
        router: u64,
        completion: Server.Service.RouterAdmission,
        op: *Operation,
    };
    const Operation = Store.Service.Op(*Request, ?@import("../station_server/router_config.zig").Built, void);

    pub fn callbacks(self: *Adapter) Server.Service.RouterAdmissionRequest {
        return .{ .context = self, .request = request };
    }

    fn run(req: *Request, db: *Store.T) Allocator.Error!Result(?@import("../station_server/router_config.zig").Built, void) {
        return .{ .ok = try Admission.routerConfig(req.gpa, db, req.router) };
    }

    fn request(context: *anyopaque, router: u64, completion: Server.Service.RouterAdmission) void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        const req = self.gpa.create(Request) catch {
            completion.complete(completion.context, null);
            return;
        };
        const operation = self.gpa.create(Operation) catch {
            self.gpa.destroy(req);
            completion.complete(completion.context, null);
            return;
        };
        req.* = .{ .gpa = self.gpa, .router = router, .completion = completion, .op = operation };
        operation.* = .{
            .context = req,
            .operation = run,
            .done = done,
        };
        if (operation.read(self.store) != null) {
            completion.complete(completion.context, null);
            self.gpa.destroy(operation);
            self.gpa.destroy(req);
        }
    }

    fn done(req: *Request, outcome: Operation.Outcome) void {
        const gpa = req.gpa;
        var built: ?@import("../station_server/router_config.zig").Built = null;
        if (outcome) |result| switch (result) {
            .ok => |value| built = value,
            .err => {},
        } else |_| {}
        if (built) |value| {
            req.completion.complete(req.completion.context, .{ .config = value.config, .data_rates = &value.data_rates });
            value.deinit(gpa);
        } else req.completion.complete(req.completion.context, null);
        gpa.destroy(req.op);
        gpa.destroy(req);
    }
};

// PORT STATUS
// source: Lns_store.Service.read in bin/lns/station_listener.ml
// status: Store worker completion now adapts to the Station async admission API.
