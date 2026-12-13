const std = @import("std");
const c = @import("core.zig");
const api = @import("root.zig");
const route = @import("router.zig").route;
const signing = @import("signing.zig");
const Io = c.Io;
const A = c.A;
const S = c.S;
const heap = c.heap;
const fmt = c.fmt;
const Store = c.Store;
const eq = c.eq;
const starts = c.starts;
const join = c.join;
const decode = c.decode;
const failure = c.failure;
const parse = c.parse;
const removePrefix = c.removePrefix;

const Request = c.Request;

// Content-Encoding describes the stored S3 representation. Zig's HTTP
// parser treats unknown representations (including aws-chunked) as an
// unsupported transfer. Reparse a copy with only that field hidden. The
// original headers remain visible to the handler. The HTTP framing fields
// and their validation are unchanged.
fn receive(server: *std.http.Server, a: A) !std.http.Server.Request {
    const raw = try server.reader.receiveHead();
    const Head = std.http.Server.Request.Head;
    const head = Head.parse(raw) catch |err| switch (err) {
        error.HttpTransferEncodingUnsupported => blk: {
            const copy = try a.dupe(u8, raw);
            var lines = std.mem.splitSequence(u8, raw, "\r\n");
            var pos = lines.first().len + 2;
            while (lines.next()) |line| {
                if (line.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(line, "content-encoding:")) copy[pos] = 'x';
                pos += line.len + 2;
            }
            break :blk try Head.parse(copy);
        },
        else => return err,
    };
    if (head.content_length != null and head.transfer_encoding != .none) return error.HttpHeadersInvalid;
    return .{ .server = server, .head = head, .head_buffer = raw };
}

fn serve(io: Io, db: *Store, stream: Io.net.Stream) !void {
    defer stream.close(io);
    var input: [16384]u8 = undefined;
    var output: [8192]u8 = undefined;
    var rd = stream.reader(io, &input);
    var wr = stream.writer(io, &output);
    var server = std.http.Server.init(&rd.interface, &wr.interface);
    var arena = std.heap.ArenaAllocator.init(heap);
    defer arena.deinit();
    const a = arena.allocator();
    while (true) {
        defer _ = arena.reset(.{ .retain_with_limit = 65536 });
        var req = receive(&server, a) catch |err| switch (err) {
            error.HttpConnectionClosing, error.ReadFailed, error.OutOfMemory => return err,
            else => {
                try wr.interface.writeAll("HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
                try wr.interface.flush();
                return;
            },
        };
        var url = std.mem.splitScalar(u8, req.head.target, '?');
        const raw = url.first();
        if (!starts(raw, "/")) return error.Invalid;
        var r = Request{ .method = req.head.method, .path = try decode(a, raw[1..], false), .raw_path = if (db.credentials != null) try a.dupe(u8, raw) else null, .query = try a.dupe(u8, url.rest()) };
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            try r.headers.append(a, .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) });
        }
        var buf: [4096]u8 = undefined;
        if ((req.head.content_length orelse 0) > 0 or req.head.transfer_encoding == .chunked) {
            if (!req.head.method.requestHasBody() or (req.head.content_length orelse 0) > 16 * 1024 * 1024) {
                req.head.expect = null;
                try req.respond("", .{ .status = @enumFromInt(413), .keep_alive = false });
                return;
            }
            const reader = try req.readerExpectContinue(&buf);
            r.body = try reader.allocRemaining(a, .limited(16 * 1024 * 1024));
        }
        var res = route(r, db, a, io) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.StoreFull => try failure(a, .service_unavailable, "StoreFull"),
            else => try failure(a, .bad_request, "InvalidRequest"),
        };
        if (res.mime.len > 0) try res.add(a, "content-type", res.mime);
        if (res.etag) |tag| try res.add(a, "etag", tag);
        if (res.range) |range| try res.add(a, "content-range", range);
        try req.respond(res.body, .{ .status = res.status, .extra_headers = res.headers.items });
        if (!req.head.keep_alive) return;
    }
}
fn client(io: Io, db: *Store, stream: Io.net.Stream) Io.Cancelable!void {
    defer db.slots.post(io);
    serve(io, db, stream) catch return;
}
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var port: u16 = 9000;
    var data_dir: ?S = null;
    var runtime_dir: ?S = null;
    var credentials: ?signing.Credentials = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (eq(args[i], "-verify-signatures")) {
            const user = init.environ_map.get("FLOCIZIG_ACCESS_KEY_ID");
            const secret = init.environ_map.get("FLOCIZIG_SECRET_ACCESS_KEY");
            if ((user == null) != (secret == null)) return error.IncompleteFixtureCredentials;
            if (user != null and (user.?.len == 0 or secret.?.len == 0)) return error.InvalidFixtureCredentials;
            credentials = .{ .access_key = user orelse "test", .secret = secret orelse "test" };
            continue;
        }
        if (eq(args[i], "-allow-local-runtimes")) {
            if (@import("builtin").os.tag != .linux) return error.UnsupportedPlatform;
            const temp = init.environ_map.get("TMPDIR") orelse "/tmp";
            if (!std.fs.path.isAbsolute(temp)) return error.InvalidTempDir;
            runtime_dir = temp;
            continue;
        }
        if (i + 1 >= args.len) return error.MissingArgument;
        const value = args[i + 1];
        if (eq(args[i], "-addr") and starts(value, "127.0.0.1:")) {
            port = try std.fmt.parseInt(u16, value[10..], 10);
        } else if (eq(args[i], "-data-dir") and value.len > 0) {
            data_dir = value;
        } else return error.InvalidArgument;
        i += 1;
    }
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var emulator = try api.Emulator.init(io, .{ .port = port, .data_dir = data_dir, .runtime_dir = runtime_dir, .credentials = credentials });
    defer emulator.deinit();
    const db = &emulator.store;
    if (runtime_dir != null) std.log.warn("Local Lambda runtimes enabled. Uploaded programs run with your user privileges.", .{});
    var group: Io.Group = .init;
    defer group.cancel(io);
    std.debug.print("flocizig listening on 127.0.0.1:{d}\n", .{port});
    while (true) {
        const stream = try server.accept(io);
        db.slots.waitUncancelable(io);
        group.concurrent(io, client, .{ io, db, stream }) catch {
            db.slots.post(io);
            stream.close(io);
        };
    }
}

test "depth limit ignores braces in strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.Invalid, parse(arena.allocator(), "[" ** 65 ++ "]" ** 65));
    _ = try parse(arena.allocator(), "\"" ++ "[" ** 100 ++ "\"");
}
test "prefix removal does not invalidate sibling keys" {
    var db = Store{};
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..100) |i| try db.save(try fmt(a, "a/{d}", .{i}), "item");
    try db.save("ab/1", "kept");
    try removePrefix(&db, a, "a/");
    try std.testing.expectEqual(@as(usize, 1), db.map.count());
    try std.testing.expectEqualStrings("kept", db.get("ab/1").?);
}

test "DynamoDB and EventBridge snapshots restore across store lifetimes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "test.json" });
    {
        var db = Store{ .snapshot = path };
        defer db.deinit();
        try db.save("ddb/example", "[\"pk\",\"\"]");
        try db.save("item/example/key", "{\"pk\":{\"S\":\"1\"}}");
        try db.save("bus/test", "{\"Name\":\"test\"}");
        try db.save("bucket/volatile", "");
        try db.flush(io, a);
    }
    var db = Store{ .snapshot = path };
    defer db.deinit();
    try db.restore(io);
    try std.testing.expectEqualStrings("[\"pk\",\"\"]", db.get("ddb/example").?);
    try std.testing.expectEqualStrings("{\"pk\":{\"S\":\"1\"}}", db.get("item/example/key").?);
    try std.testing.expectEqualStrings("{\"Name\":\"test\"}", db.get("bus/test").?);
    try std.testing.expect(db.get("bucket/volatile") == null);
}

test {
    std.testing.refAllDecls(api);
    std.testing.refAllDecls(@import("s3.zig"));
    _ = @import("dates.zig");
    _ = @import("event_pattern.zig");
    _ = @import("ddb_condition.zig");
    _ = @import("ddb_update.zig");
    _ = @import("lambda.zig");
}
