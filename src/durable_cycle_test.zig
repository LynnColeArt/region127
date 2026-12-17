//! Durable S3 bodies under the leak-checking test allocator: small bodies
//! stay in the retained heap with their durable file, large bodies map from
//! s3-objects, and both restore.
//! Run directly: zig test --dep region127 -Mroot=src/durable_cycle_test.zig -Mregion127=src/root.zig
const std = @import("std");
const c = @import("core.zig");
const api = @import("root.zig");

const body_small = "0123456789abcdef" ** 64; // 1024 bytes, below the 1 MiB threshold

test "500 durable put/delete cycles keep the store and allocator balanced" {
    const t = std.testing;
    var app = try api.Emulator.init(t.io, .{});
    defer app.deinit();
    var cycles: usize = 0;
    while (cycles < 500) : (cycles += 1) {
        var request_arena = std.heap.ArenaAllocator.init(t.allocator);
        defer request_arena.deinit();
        const ra = request_arena.allocator();
        const response = try app.request(ra, .{ .method = .PUT, .path = "sample", .query = "", .body = body_small });
        try t.expectEqual(.ok, response.status);
        var delete_arena = std.heap.ArenaAllocator.init(t.allocator);
        defer delete_arena.deinit();
        const deleted = try app.request(delete_arena.allocator(), .{ .method = .DELETE, .path = "sample", .query = "" });
        try t.expectEqual(.no_content, deleted.status);
    }
}

test "durable small and large bodies restore and keep the allocator balanced" {
    const t = std.testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.io;
    const dir = try c.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const large = "largebody" ** (128 * 1024); // 1 MiB, at the durable threshold
    {
        var app = try api.Emulator.init(io, .{ .data_dir = dir });
        defer app.deinit();
        {
            var setup = std.heap.ArenaAllocator.init(t.allocator);
            defer setup.deinit();
            const sa = setup.allocator();
            for ([_]api.Request{
                .{ .method = .PUT, .path = "bucket", .query = "", .body = "" },
                .{ .method = .PUT, .path = "bucket/keep.bin", .query = "", .body = body_small },
                .{ .method = .PUT, .path = "bucket/large.bin", .query = "", .body = large },
            }) |request| {
                const response = try app.request(sa, request);
                try t.expect(response.status.class() == .success);
            }
        }
        // Small-body churn: allocator checks run at every scale.
        var cycles: usize = 0;
        while (cycles < 300) : (cycles += 1) {
            var request_arena = std.heap.ArenaAllocator.init(t.allocator);
            defer request_arena.deinit();
            const ra = request_arena.allocator();
            const response = try app.request(ra, .{ .method = .PUT, .path = "bucket/churn.bin", .query = "", .body = body_small });
            try t.expectEqual(.ok, response.status);
            var delete_arena = std.heap.ArenaAllocator.init(t.allocator);
            defer delete_arena.deinit();
            _ = try app.request(delete_arena.allocator(), .{ .method = .DELETE, .path = "bucket/churn.bin", .query = "" });
        }
    }
    {
        var app = try api.Emulator.init(io, .{ .data_dir = dir });
        defer app.deinit();
        {
            var check = std.heap.ArenaAllocator.init(t.allocator);
            defer check.deinit();
            const ca = check.allocator();
            const small = try app.request(ca, .{ .method = .GET, .path = "bucket/keep.bin", .query = "" });
            try t.expectEqualStrings(body_small, small.body);
            const big = try app.request(ca, .{ .method = .GET, .path = "bucket/large.bin", .query = "" });
            try t.expectEqualStrings(large, big.body);
            _ = try app.request(ca, .{ .method = .DELETE, .path = "bucket/keep.bin", .query = "" });
        }
    }
}
