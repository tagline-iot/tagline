//! `WssBase` against the OCaml `uri` library: the rows are the output of a
//! scratch OCaml program run in the source switch (`Uri.of_string`, the
//! `valid_public_wss_base` match, the base trimming of `create`, then
//! `Uri.path`/`Uri.to_string` of the endpoint for router
//! 0x0102030405060708).

const std = @import("std");
const testing = std.testing;
const gpa = testing.allocator;
const WssBase = @import("../wss_base.zig");

const Accepted = struct { router_info: []const u8, data_path: []const u8, endpoint: []const u8 };

const Row = struct {
    input: []const u8,
    ocaml: union(enum) {
        accepted: Accepted,
        rejected,
        /// Accepted by OCaml only through its lenient parse (a non-numeric
        /// port or stray characters in the host become path text). The
        /// strict parser rejects these (PORTING.md §10).
        lenient,
    },
};

const rows = [_]Row{
    .{ .input = "wss://station.test", .ocaml = .{ .accepted = .{ .router_info = "/router-info", .data_path = "/gateway/0102030405060708", .endpoint = "wss://station.test/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/", .ocaml = .{ .accepted = .{ .router_info = "/router-info", .data_path = "/gateway/0102030405060708", .endpoint = "wss://station.test/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test///", .ocaml = .{ .accepted = .{ .router_info = "/router-info", .data_path = "/gateway/0102030405060708", .endpoint = "wss://station.test/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/lns/", .ocaml = .{ .accepted = .{ .router_info = "/lns/router-info", .data_path = "/lns/gateway/0102030405060708", .endpoint = "wss://station.test/lns/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/lns//", .ocaml = .{ .accepted = .{ .router_info = "/lns/router-info", .data_path = "/lns/gateway/0102030405060708", .endpoint = "wss://station.test/lns/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test:443/lns", .ocaml = .{ .accepted = .{ .router_info = "/lns/router-info", .data_path = "/lns/gateway/0102030405060708", .endpoint = "wss://station.test:443/lns/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test:", .ocaml = .{ .accepted = .{ .router_info = "/router-info", .data_path = "/gateway/0102030405060708", .endpoint = "wss://station.test/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test:abc/x", .ocaml = .lenient },
    .{ .input = "wss://[::1]:8443/a", .ocaml = .{ .accepted = .{ .router_info = "/a/router-info", .data_path = "/a/gateway/0102030405060708", .endpoint = "wss://[::1]:8443/a/gateway/0102030405060708" } } },
    .{ .input = "wss://[::1/a", .ocaml = .rejected },
    .{ .input = "wss://user@station.test", .ocaml = .rejected },
    .{ .input = "wss://@station.test", .ocaml = .rejected },
    .{ .input = "wss://station.test?", .ocaml = .rejected },
    .{ .input = "wss://station.test?a=1", .ocaml = .rejected },
    .{ .input = "wss://station.test#", .ocaml = .rejected },
    .{ .input = "wss://station.test#f", .ocaml = .rejected },
    .{ .input = "WSS://station.test", .ocaml = .{ .accepted = .{ .router_info = "/router-info", .data_path = "/gateway/0102030405060708", .endpoint = "wss://station.test/gateway/0102030405060708" } } },
    .{ .input = "Wss://Station.Test/A%20B", .ocaml = .{ .accepted = .{ .router_info = "/A%20B/router-info", .data_path = "/A%20B/gateway/0102030405060708", .endpoint = "wss://Station.Test/A%20B/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/a b", .ocaml = .{ .accepted = .{ .router_info = "/a%20b/router-info", .data_path = "/a%20b/gateway/0102030405060708", .endpoint = "wss://station.test/a%20b/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/a%2Fb/", .ocaml = .{ .accepted = .{ .router_info = "/a%2Fb/router-info", .data_path = "/a%2Fb/gateway/0102030405060708", .endpoint = "wss://station.test/a%2Fb/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/\xc3\xa4", .ocaml = .{ .accepted = .{ .router_info = "/%C3%A4/router-info", .data_path = "/%C3%A4/gateway/0102030405060708", .endpoint = "wss://station.test/%C3%A4/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/a;b", .ocaml = .{ .accepted = .{ .router_info = "/a;b/router-info", .data_path = "/a;b/gateway/0102030405060708", .endpoint = "wss://station.test/a;b/gateway/0102030405060708" } } },
    .{ .input = "ws://station.test", .ocaml = .rejected },
    .{ .input = "https://station.test", .ocaml = .rejected },
    .{ .input = "wss:///path", .ocaml = .rejected },
    .{ .input = "wss://", .ocaml = .rejected },
    .{ .input = "wss:station.test", .ocaml = .rejected },
    .{ .input = "wss:/station.test", .ocaml = .rejected },
    .{ .input = "//station.test", .ocaml = .rejected },
    .{ .input = "station.test", .ocaml = .rejected },
    .{ .input = "wss://station.test/%zz", .ocaml = .{ .accepted = .{ .router_info = "/%25zz/router-info", .data_path = "/%25zz/gateway/0102030405060708", .endpoint = "wss://station.test/%25zz/gateway/0102030405060708" } } },
    .{ .input = "wss://sta tion.test/", .ocaml = .lenient },
    .{ .input = "wss://station.test/a?b#c", .ocaml = .rejected },
    .{ .input = "wss://a:b@station.test", .ocaml = .rejected },
    .{ .input = "", .ocaml = .rejected },
    .{ .input = "wss://station.test:0", .ocaml = .{ .accepted = .{ .router_info = "/router-info", .data_path = "/gateway/0102030405060708", .endpoint = "wss://station.test:0/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/~user/", .ocaml = .{ .accepted = .{ .router_info = "/~user/router-info", .data_path = "/~user/gateway/0102030405060708", .endpoint = "wss://station.test/~user/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/a+b", .ocaml = .{ .accepted = .{ .router_info = "/a+b/router-info", .data_path = "/a+b/gateway/0102030405060708", .endpoint = "wss://station.test/a+b/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/a%", .ocaml = .{ .accepted = .{ .router_info = "/a%25/router-info", .data_path = "/a%25/gateway/0102030405060708", .endpoint = "wss://station.test/a%25/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test\\x", .ocaml = .lenient },
    .{ .input = "wss://station.test/[x]", .ocaml = .{ .accepted = .{ .router_info = "/%5Bx%5D/router-info", .data_path = "/%5Bx%5D/gateway/0102030405060708", .endpoint = "wss://station.test/%5Bx%5D/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/!$&'()*+,;=:@", .ocaml = .{ .accepted = .{ .router_info = "/!$&'()*+,;=:@/router-info", .data_path = "/!$&'()*+,;=:@/gateway/0102030405060708", .endpoint = "wss://station.test/!$&'()*+,;=:@/gateway/0102030405060708" } } },
};

test "wss base matches the OCaml uri library" {
    const router: u64 = 0x0102030405060708;
    for (rows) |row| {
        switch (row.ocaml) {
            .rejected, .lenient => {
                try testing.expect(!WssBase.valid(row.input));
                try testing.expectError(error.InvalidArgument, WssBase.parse(gpa, row.input));
            },
            .accepted => |expected| {
                try testing.expect(WssBase.valid(row.input));
                const base = try WssBase.parse(gpa, row.input);
                defer base.deinit(gpa);
                const router_info = try std.mem.concat(gpa, u8, &.{ base.path, "/router-info" });
                defer gpa.free(router_info);
                try testing.expectEqualStrings(expected.router_info, router_info);
                try testing.expect(base.isDiscovery(router_info) and base.isDiscovery("/router-info"));
                const path = try base.endpointPath(gpa, router);
                defer gpa.free(path);
                try testing.expectEqualStrings(expected.data_path, path);
                const uri = try base.endpoint(gpa, router);
                defer gpa.free(uri);
                try testing.expectEqualStrings(expected.endpoint, uri);
            },
        }
    }
}
