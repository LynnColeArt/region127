const std = @import("std");
const region127 = @import("region127");

pub fn main(init: std.process.Init) !void {
    var app = try region127.Emulator.init(init.io, .{});
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bucket = try app.request(a, .{ .method = .PUT, .path = "example", .query = "" });
    if (bucket.status != .ok) return error.CreateBucketFailed;
    const put = try app.request(a, .{ .method = .PUT, .path = "example/hello", .query = "", .body = try a.dupe(u8, "hello") });
    if (put.status != .ok) return error.PutObjectFailed;
    _ = arena.reset(.free_all);
    const get = try app.request(a, .{ .method = .GET, .path = "example/hello", .query = "" });
    if (get.status != .ok or !std.mem.eql(u8, get.body, "hello")) return error.GetObjectFailed;
    std.debug.print("Read {s} from the embedded S3 service.\n", .{get.body});
}
