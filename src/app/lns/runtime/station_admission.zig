//! Store worker adapter for asynchronous Station router admission.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Admission = @import("../station_admission.zig");
const Server = @import("../station_server.zig");

pub const Adapter = struct {
    gpa: Allocator,
    store_path: []const u8,

    pub fn callbacks(self: *Adapter) Server.Service.RouterAdmissionRequest {
        return .{ .context = self, .request = request };
    }

    fn request(context: *anyopaque, router: u64, completion: Server.Service.RouterAdmission) void {
        const self: *Adapter = @ptrCast(@alignCast(context));
        const built = Admission.loadRouterConfig(self.gpa, self.store_path, router) catch {
            completion.complete(completion.context, null);
            return;
        } orelse {
            completion.complete(completion.context, null);
            return;
        };
        defer built.deinit(self.gpa);
        completion.complete(completion.context, .{ .config = built.config, .data_rates = &built.data_rates });
    }
};

// PORT STATUS
// source: Station router admission callback
// status: Store-backed config is delivered through the async completion API.
