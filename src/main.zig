const std = @import("std");
const c = @import("core.zig");
const api = @import("root.zig");
const body = @import("http_body.zig");
const Pool = @import("connections.zig");
const route = @import("router.zig").route;
const signing = @import("signing.zig");
const Io = c.Io;
const A = c.A;
const S = c.S;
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
    var head = Head.parse(raw) catch |err| switch (err) {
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
    // An unframed request has no body. Make that explicit before
    // std.http.Server discards a body on a keep-alive connection.
    if (head.content_length == null and head.transfer_encoding == .none and head.method.requestHasBody()) head.content_length = 0;
    return .{ .server = server, .head = head, .head_buffer = raw };
}

fn reject(req: *std.http.Server.Request, status: std.http.Status) !void {
    req.head.expect = null;
    try req.respond("", .{ .status = status, .keep_alive = false });
}

fn validEscapes(path: S) bool {
    var rest = path;
    while (std.mem.findScalar(u8, rest, '%')) |start| {
        rest = rest[start + 1 ..];
        if (rest.len < 2 or !std.ascii.isHex(rest[0]) or !std.ascii.isHex(rest[1])) return false;
        rest = rest[2..];
    }
    return true;
}

fn serve(io: Io, db: *Store, stream: Io.net.Stream, entry: *Pool.Entry, timeout_ms: i64) !void {
    var input: [16384]u8 = undefined;
    var output: [8192]u8 = undefined;
    var buf: [4096]u8 = undefined;
    var rd = stream.reader(io, &input);
    var wr = stream.writer(io, &output);
    var server = std.http.Server.init(&rd.interface, &wr.interface);
    // Bound arena growth from decoded JSON, listings, and transformed data.
    // A connection has a single worker and reuses at most 256 KiB of its arena.
    var backing: std.heap.DebugAllocator(.{
        .enable_memory_limit = true,
        .thread_safe = false,
        .stack_trace_frames = 0,
        .safety = true,
    }) = .init;
    backing.requested_memory_limit = @max(256 * 1024 * 1024, @max(db.max_body_bytes, db.max_multipart_bytes) + 64 * 1024 * 1024);
    defer _ = backing.deinit();
    var arena = std.heap.ArenaAllocator.init(backing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    while (true) {
        defer _ = arena.reset(.{ .retain_with_limit = 256 * 1024 });
        entry.arm(io, timeout_ms);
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
        for (req.head.target) |ch| if (ch <= 32 or ch == 127) return reject(&req, .bad_request);
        if (!starts(raw, "/") or !validEscapes(raw)) return reject(&req, .bad_request);
        if (req.head.expect) |expect| {
            if (!eq(expect, "100-continue")) return reject(&req, .expectation_failed);
        }
        var r = Request{ .method = req.head.method, .path = try decode(a, raw[1..], false), .raw_path = if (db.credentials != null) try a.dupe(u8, raw) else null, .query = try a.dupe(u8, url.rest()) };
        if (!std.unicode.utf8ValidateSlice(r.path)) return reject(&req, .bad_request);
        var it = std.mem.splitSequence(u8, req.head_buffer, "\r\n");
        _ = it.first();
        var host = false;
        while (it.next()) |line| {
            if (line.len == 0) break;
            const h = body.header(line) catch return reject(&req, .bad_request);
            if (!std.unicode.utf8ValidateSlice(h.value)) return reject(&req, .bad_request);
            if (std.ascii.eqlIgnoreCase(h.name, "transfer-encoding") and !eq(h.value, "chunked")) return reject(&req, .bad_request);
            if (std.ascii.eqlIgnoreCase(h.name, "host")) {
                if (host or h.value.len == 0) return reject(&req, .bad_request);
                host = true;
            }
            if (std.ascii.eqlIgnoreCase(h.name, "content-length")) {
                for (h.value) |b| if (!std.ascii.isDigit(b)) return reject(&req, .bad_request);
            }
            try r.headers.append(a, .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) });
        }
        if (!host and req.head.version == .@"HTTP/1.1") return reject(&req, .bad_request);
        const length = req.head.content_length orelse 0;
        if (length > db.max_body_bytes) return reject(&req, .payload_too_large);
        if (length > 0 or req.head.transfer_encoding == .chunked) {
            if (!req.head.method.requestHasBody()) return reject(&req, .bad_request);
            if (req.head.transfer_encoding == .chunked) {
                if (req.head.expect != null) {
                    try req.writeExpectContinue();
                    try wr.interface.flush();
                }
                // All head slices needed by the router have already been copied.
                r.body = body.readChunked(&rd.interface, a, db.max_body_bytes) catch |err| switch (err) {
                    error.TooLarge => return reject(&req, .payload_too_large),
                    error.OutOfMemory => return err,
                    else => return reject(&req, .bad_request),
                };
                // We consumed the final CRLF and any trailers. Pipelined bytes
                // remain in rd, exactly as for a completed fixed-length body.
                server.reader.state = .ready;
            } else {
                const reader = try req.readerExpectContinue(&buf);
                r.body = reader.readAlloc(a, @intCast(length)) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return reject(&req, .bad_request),
                };
            }
        }
        entry.disarm();
        var res = route(r, db, a, io) catch |err| switch (err) {
            error.OutOfMemory => return reject(&req, .service_unavailable),
            error.StoreFull => try failure(a, .service_unavailable, "StoreFull"),
            else => try failure(a, .bad_request, "InvalidRequest"),
        };
        if (res.mime.len > 0) try res.add(a, "content-type", res.mime);
        if (res.etag) |tag| try res.add(a, "etag", tag);
        if (res.range) |range| try res.add(a, "content-range", range);
        entry.arm(io, timeout_ms);
        if (res.file) |fb| {
            var file_buf: [64 * 1024]u8 = undefined;
            var out_buf: [8192]u8 = undefined;
            defer fb.file.close(io);
            var writer = try req.respondStreaming(&out_buf, .{
                .content_length = fb.len,
                .respond_options = .{ .status = res.status, .extra_headers = res.headers.items },
            });
            var pos = fb.offset;
            var left = fb.len;
            if (req.head.method == .HEAD) {
                // The body is elided, but the writer still has to consume the
                // declared length. Avoid reading the file for a HEAD request.
                @memset(file_buf[0..@min(left, file_buf.len)], 0);
                while (left > 0) {
                    const n = @min(left, file_buf.len);
                    try writer.writer.writeAll(file_buf[0..n]);
                    left -= n;
                }
            } else while (left > 0) {
                const want = @min(left, file_buf.len);
                const n = try fb.file.readPositionalAll(io, file_buf[0..want], pos);
                if (n == 0) return error.ShortRead;
                try writer.writer.writeAll(file_buf[0..n]);
                pos += n;
                left -= n;
            }
            try writer.end();
        } else try req.respond(res.body, .{ .status = res.status, .extra_headers = res.headers.items });
        if (!req.head.keep_alive) return;
    }
}
fn client(io: Io, db: *Store, stream: Io.net.Stream, pool: *Pool, entry: *Pool.Entry) Io.Cancelable!void {
    defer pool.release(io, entry);
    serve(io, db, stream, entry, pool.timeout_ms) catch return;
}
fn regionFromEnv(init: std.process.Init, primary: S, fallback: S) S {
    for ([_]S{ primary, fallback }) |name| {
        if (init.environ_map.get(name)) |region| if (region.len > 0) return region;
    }
    return "us-east-1";
}

fn fixtureCredentials(init: std.process.Init) !signing.Credentials {
    // A partial configuration must never pick up the other key from a
    // different prefix, or silently fall back to the default fixture.
    inline for (.{ "REGION127_", "FLOCIZIG_" }) |prefix| {
        const user = init.environ_map.get(prefix ++ "ACCESS_KEY_ID");
        const secret = init.environ_map.get(prefix ++ "SECRET_ACCESS_KEY");
        if (user != null or secret != null) {
            const id = user orelse return error.IncompleteFixtureCredentials;
            const key = secret orelse return error.IncompleteFixtureCredentials;
            if (id.len == 0 or key.len == 0) return error.InvalidFixtureCredentials;
            return .{ .access_key = id, .secret = key };
        }
    }
    return .{ .access_key = "test", .secret = "test" };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var port: u16 = 9000;
    var pool = Pool{};
    var data_dir: ?S = null;
    var runtime_dir: ?S = null;
    var credentials: ?signing.Credentials = null;
    var max_store_bytes: ?usize = 512 * 1024 * 1024;
    var max_entries: ?usize = 100_000;
    var max_body_bytes: usize = 16 * 1024 * 1024;
    var max_multipart_bytes: usize = 64 * 1024 * 1024;
    var disk_storage = false;
    var s3_volatile = false;
    var i: usize = if (args.len > 1 and eq(args[1], "serve")) 2 else 1;
    while (i < args.len) : (i += 1) {
        if (eq(args[i], "--help") or eq(args[i], "-h") or eq(args[i], "-help")) {
            std.debug.print(
                \\Region 127 | Local AWS emulator
                \\Usage: region127 [serve] [options]
                \\  -addr 127.0.0.1:PORT     Listen on loopback (default 9000, 0 chooses a free port)
                \\  -data-dir PATH           Persist DynamoDB, EventBridge and S3 state
                \\  -s3-volatile             Keep S3 objects in memory even with -data-dir
                \\  -io-timeout-ms N         Socket timeout in milliseconds (100 to 300000, default 15000)
                \\  -verify-signatures       Check fixture signatures (default credentials test/test)
                \\                           Set REGION127_ACCESS_KEY_ID and REGION127_SECRET_ACCESS_KEY together.
                \\  -allow-local-runtimes    Run trusted provided.* Lambda programs as your user on Linux
                \\                           Uploaded code has host access. Enable only for trusted clients.
                \\  -store-limit-mb N        Retained-store ceiling in MiB (0 disables, default 512)
                \\  -max-entries N           Retained entry ceiling (0 disables, default 100000)
                \\  -max-body-mb N           Request body ceiling in MiB (1 to 1024, default 16)
                \\  -multipart-limit-mb N    Assembled multipart ceiling in MiB (1 to 1024, default 64)
                \\  -disk-storage            Keep large retained values in files under -data-dir
                \\
            , .{});
            return;
        }
        if (eq(args[i], "-verify-signatures")) {
            credentials = try fixtureCredentials(init);
            continue;
        }
        if (eq(args[i], "-allow-local-runtimes")) {
            if (@import("builtin").os.tag != .linux) return error.UnsupportedPlatform;
            const temp = init.environ_map.get("TMPDIR") orelse "/tmp";
            if (!std.fs.path.isAbsolute(temp)) return error.InvalidTempDir;
            runtime_dir = temp;
            continue;
        }
        if (eq(args[i], "-disk-storage")) {
            disk_storage = true;
            continue;
        }
        if (eq(args[i], "-s3-volatile")) {
            s3_volatile = true;
            continue;
        }
        if (i + 1 >= args.len) return error.MissingArgument;
        const value = args[i + 1];
        if (eq(args[i], "-addr") and starts(value, "127.0.0.1:")) {
            port = try std.fmt.parseInt(u16, value[10..], 10);
        } else if (eq(args[i], "-io-timeout-ms")) {
            pool.timeout_ms = try std.fmt.parseInt(i64, value, 10);
            if (pool.timeout_ms < 100 or pool.timeout_ms > 300000) return error.InvalidTimeout;
        } else if (eq(args[i], "-data-dir") and value.len > 0) {
            data_dir = value;
        } else if (eq(args[i], "-store-limit-mb")) {
            const mb = try std.fmt.parseInt(usize, value, 10);
            if (mb > 1024 * 1024) return error.InvalidStoreLimit;
            max_store_bytes = if (mb == 0) null else mb * 1024 * 1024;
        } else if (eq(args[i], "-max-entries")) {
            const count = try std.fmt.parseInt(usize, value, 10);
            max_entries = if (count == 0) null else count;
        } else if (eq(args[i], "-max-body-mb")) {
            const mb = try std.fmt.parseInt(usize, value, 10);
            if (mb < 1 or mb > 1024) return error.InvalidBodyLimit;
            max_body_bytes = mb * 1024 * 1024;
        } else if (eq(args[i], "-multipart-limit-mb")) {
            const mb = try std.fmt.parseInt(usize, value, 10);
            if (mb < 1 or mb > 1024) return error.InvalidMultipartLimit;
            max_multipart_bytes = mb * 1024 * 1024;
        } else return error.InvalidArgument;
        i += 1;
    }
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    port = server.socket.address.getPort();
    var emulator = try api.Emulator.init(io, .{
        .port = port,
        .s3_region = regionFromEnv(init, "FLOCI_REGION", "AWS_REGION"),
        .sqs_region = regionFromEnv(init, "AWS_REGION", "AWS_DEFAULT_REGION"),
        .data_dir = data_dir,
        .runtime_dir = runtime_dir,
        .credentials = credentials,
        .max_store_bytes = max_store_bytes,
        .max_entries = max_entries,
        .max_body_bytes = max_body_bytes,
        .max_multipart_bytes = max_multipart_bytes,
        .disk_storage = disk_storage,
        .s3_volatile = s3_volatile,
    });
    defer emulator.deinit();
    const db = &emulator.store;
    if (runtime_dir != null) std.log.warn("Local Lambda runtimes enabled. Uploaded programs run with your user privileges.", .{});
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, Pool.monitor, .{ &pool, io });
    std.debug.print("region127 listening on 127.0.0.1:{d}\n", .{port});
    while (true) {
        const stream = try server.accept(io);
        const entry = pool.acquire(io, stream);
        group.concurrent(io, client, .{ io, db, stream, &pool, entry }) catch pool.release(io, entry);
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
    for (0..100) |i| try db.save(try c.fmt(a, "a/{d}", .{i}), "item");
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
        try db.flush(io);
    }
    var db = Store{ .snapshot = path };
    defer db.deinit();
    try db.restore(io);
    try std.testing.expectEqualStrings("[\"pk\",\"\"]", db.get("ddb/example").?);
    try std.testing.expectEqualStrings("{\"pk\":{\"S\":\"1\"}}", db.get("item/example/key").?);
    try std.testing.expectEqualStrings("{\"Name\":\"test\"}", db.get("bus/test").?);
    try std.testing.expectEqualStrings("", db.get("bucket/volatile").?);
}

test {
    std.testing.refAllDecls(api);
    _ = @import("allocation_test.zig");
    std.testing.refAllDecls(@import("s3.zig"));
    _ = @import("dates.zig");
    _ = @import("event_pattern.zig");
    _ = @import("ddb_condition.zig");
    _ = @import("ddb_update.zig");
    _ = @import("lambda.zig");
    _ = @import("schedule_expr.zig");
    _ = @import("scheduler.zig");
    _ = @import("scheduler_test.zig");
    _ = @import("durable_cycle_test.zig");
}
