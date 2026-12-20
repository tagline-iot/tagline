//! Reservation policy for Basic Station TX outcomes.

const Domain = @import("../domain.zig");
const Store = @import("../store.zig");
const Station = @import("../station_server.zig");

pub const ReservationDisposition = enum { retain, release };

pub const Release = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Domain.Eui64, Domain.TenantId, i64) void,
};

pub fn fromStation(outcome: Station.Outcome) Domain.Attempt.Outcome {
    return switch (outcome) {
        .confirmed => .accepted,
        .failed => .{ .rejected = .{ .unknown = "STATION_FAILED" } },
    };
}

pub fn reservationDisposition(outcome: Domain.Attempt.Outcome) ReservationDisposition {
    return switch (outcome) {
        .accepted => .retain,
        .rejected, .timeout => .release,
    };
}

/// Apply the reservation side effect after Store has correlated a Station
/// outcome to an attempt. A missing attempt never releases a reservation.
pub fn complete(outcome: Domain.Attempt.Outcome, attempt: ?Store.DownlinkTx.GatewayAttempt, gateway: Domain.Eui64, release: Release) void {
    if (reservationDisposition(outcome) == .release) if (attempt) |value| {
        release.call(release.context, gateway, value.tenant, value.downlink_id);
    };
}

test "Station confirmation retains airtime reservation; failure releases it" {
    const std = @import("std");
    try std.testing.expectEqual(ReservationDisposition.retain, reservationDisposition(.accepted));
    try std.testing.expectEqual(ReservationDisposition.release, reservationDisposition(.{ .rejected = .{ .unknown = "STATION_FAILED" } }));
    try std.testing.expectEqual(ReservationDisposition.release, reservationDisposition(.timeout));
}
