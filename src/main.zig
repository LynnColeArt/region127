const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const S = []const u8;
const heap = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;
const fmt = std.fmt.allocPrint;
const V = std.json.Value;
const Response = struct {
    status: std.http.Status = .ok,
    body: S = "",
    mime: S = "application/xml",
    etag: ?S = null,
    range: ?S = null,
};
const Entry = struct {
    data: S,
    mime: S,
    tag: [40]u8 = undefined,
    len: usize = 0,
    fn setTag(self: *Entry, value: S) !void {
        if (value.len > self.tag.len) return error.Invalid;
        @memcpy(self.tag[0..value.len], value);
        self.len = value.len;
    }
    fn etag(self: *const Entry) S {
        return self.tag[0..self.len];
    }
    fn free(self: Entry) void {
        heap.free(self.data);
        heap.free(self.mime);
    }
};
const Store = struct {
    // Map keys and values own their allocations. Only access them under mutex.
    // Responses must copy retained bytes into the request arena before unlocking.
    mutex: Io.Mutex = .init,
    slots: Io.Semaphore = .{ .permits = 64 },
    port: u16 = 9000,
    map: std.StringHashMap(Entry) = std.StringHashMap(Entry).init(heap),
    id: u64 = 0,
    retained: usize = 0,

    snapshot: ?S = null,
    dirty: bool = false,

    fn persistent(k: S) bool {
        return starts(k, "ddb/") or starts(k, "item/") or starts(k, "bus/") or starts(k, "rule/");
    }
    fn restore(self: *Store, io: Io) !void {
        const path = self.snapshot orelse return;
        var arena = std.heap.ArenaAllocator.init(heap);
        defer arena.deinit();
        const a = arena.allocator();
        const bytes = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(128 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const doc = try parse(a, bytes);
        if (doc != .object) return error.InvalidSnapshot;
        var it = doc.object.iterator();
        while (it.next()) |e| {
            const k = e.key_ptr.*;
            if (!persistent(k) or e.value_ptr.* != .string) return error.InvalidSnapshot;
            const data = e.value_ptr.string;
            const val = try parse(a, data);
            if (starts(k, "ddb/")) {
                if (val != .array or val.array.items.len != 2) return error.InvalidSnapshot;
                for (val.array.items) |attr| if (attr != .string) return error.InvalidSnapshot;
            } else if (val != .object) return error.InvalidSnapshot;
            try self.save(k, data);
        }
        self.dirty = false;
    }
    fn flush(self: *Store, io: Io, a: A) !void {
        const path = self.snapshot orelse return;
        if (!self.dirty) return;
        var doc = V{ .object = .empty };
        var it = self.map.iterator();
        while (it.next()) |e| if (persistent(e.key_ptr.*)) {
            try doc.object.put(a, e.key_ptr.*, .{ .string = e.value_ptr.data });
        };
        const bytes = try encode(a, doc);
        if (bytes.len >= 128 * 1024 * 1024) return error.SnapshotTooLarge;
        var af = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
        defer af.deinit(io);
        try af.file.writeStreamingAll(io, bytes);
        try af.replace(io);
        self.dirty = false;
    }
    fn deinit(self: *Store) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            heap.free(e.key_ptr.*);
            e.value_ptr.free();
        }
        self.map.deinit();
    }
    fn put(self: *Store, k: S, d: S, mime: S) !void {
        const existing = self.map.get(k);
        const prior = if (existing) |old| k.len + old.data.len + old.mime.len else 0;
        const total = self.retained - prior + k.len + d.len + mime.len;
        if (total > 512 * 1024 * 1024 or (existing == null and self.map.count() >= 100000)) return error.StoreFull;
        const data = try heap.dupe(u8, d);
        errdefer heap.free(data);
        const typ = try heap.dupe(u8, mime);
        errdefer heap.free(typ);
        const key = try heap.dupe(u8, k);
        errdefer heap.free(key);
        var hash: [16]u8 = undefined;
        if (starts(k, "s3/") or starts(k, "part/")) std.crypto.hash.Md5.hash(d, &hash, .{}) else hash = @splat(0);
        const r = try self.map.getOrPut(key);
        if (r.found_existing) {
            heap.free(key);
            r.value_ptr.free();
        }
        if (self.snapshot != null and persistent(k)) self.dirty = true;
        self.retained = total;
        r.value_ptr.* = .{ .data = data, .mime = typ };
        r.value_ptr.setTag(&("\"".* ++ std.fmt.bytesToHex(hash, .lower) ++ "\"".*)) catch unreachable;
    }
    fn save(self: *Store, k: S, d: S) !void {
        try self.put(k, d, "");
    }
    fn get(self: *Store, k: S) ?S {
        return (self.map.get(k) orelse return null).data;
    }
    fn remove(self: *Store, k: S) void {
        if (self.map.fetchRemove(k)) |old| {
            if (self.snapshot != null and persistent(k)) self.dirty = true;
            self.retained -= old.key.len + old.value.data.len + old.value.mime.len;
            heap.free(old.key);
            old.value.free();
        }
    }
    fn keys(self: *Store, a: A, p: S) ![]S {
        var names: std.ArrayList(S) = .empty;
        var it = self.map.keyIterator();
        while (it.next()) |k| if (starts(k.*, p)) {
            try names.append(a, k.*);
        };
        std.mem.sort(S, names.items, {}, less);
        return names.items;
    }
    fn less(_: void, x: S, y: S) bool {
        return std.mem.lessThan(u8, x, y);
    }
};
fn eq(x: S, y: S) bool {
    return std.mem.eql(u8, x, y);
}
fn starts(x: S, y: S) bool {
    return std.mem.startsWith(u8, x, y);
}
fn join(a: A, parts: []const S) !S {
    return std.mem.join(a, "/", parts);
}
fn decode(a: A, s: S, form: bool) !S {
    const b = try a.dupe(u8, s);
    if (form) for (b) |*c| {
        if (c.* == '+') c.* = ' ';
    };
    return std.Uri.percentDecodeInPlace(b);
}
fn param(a: A, q: S, name: S) !S {
    var it = std.mem.splitScalar(u8, q, '&');
    while (it.next()) |s| {
        var pair = std.mem.splitScalar(u8, s, '=');
        if (eq(pair.first(), name)) return decode(a, pair.rest(), true);
    }
    return "";
}
fn xml(a: A, s: S) !S {
    var out = s;
    inline for (.{ .{ "&", "&amp;" }, .{ "<", "&lt;" }, .{ ">", "&gt;" } }) |p| if (std.mem.find(u8, out, p[0]) != null) {
        out = try std.mem.replaceOwned(u8, a, out, p[0], p[1]);
    };
    return out;
}
fn failure(a: A, status: std.http.Status, code: S) !Response {
    return .{ .status = status, .body = try fmt(a, "<Error><Code>{s}</Code></Error>", .{code}) };
}
fn has(q: S, name: S) bool {
    var it = std.mem.splitScalar(u8, q, '&');
    while (it.next()) |p| {
        var pair = std.mem.splitScalar(u8, p, '=');
        if (eq(pair.first(), name)) return true;
    }
    return false;
}
fn rangeResponse(a: A, data: S, range: S) !Response {
    if (!starts(range, "bytes=") or data.len == 0) return error.Invalid;
    var pair = std.mem.splitScalar(u8, range[6..], '-');
    const left = pair.first();
    const right = pair.next() orelse return error.Invalid;
    if (pair.next() != null) return error.Invalid;
    const start = if (left.len == 0) data.len -| try std.fmt.parseInt(usize, right, 10) else try std.fmt.parseInt(usize, left, 10);
    const end = if (left.len == 0 or right.len == 0) data.len - 1 else @min(data.len - 1, try std.fmt.parseInt(usize, right, 10));
    if (start > end) return error.Invalid;
    return .{ .status = .partial_content, .body = try a.dupe(u8, data[start .. end + 1]), .range = try fmt(a, "bytes {d}-{d}/{d}", .{ start, end, data.len }) };
}
fn element(doc: S, comptime tag: S) !S {
    const open = "<" ++ tag ++ ">";
    const i = std.mem.find(u8, doc, open) orelse return error.Invalid;
    const rest = doc[i + open.len ..];
    return rest[0 .. std.mem.find(u8, rest, "</" ++ tag ++ ">") orelse return error.Invalid];
}
fn multipart(db: *Store, a: A, m: std.http.Method, k: S, q: S, data: S, mime: S) !Response {
    if (m == .POST and has(q, "uploads")) {
        const id = try next(db, a);
        try db.put(try join(a, &.{ "upload", id }), k, mime);
        return .{ .body = try fmt(a, "<InitiateMultipartUploadResult><UploadId>{s}</UploadId></InitiateMultipartUploadResult>", .{id}) };
    }
    const id = try param(a, q, "uploadId");
    const upload = try join(a, &.{ "upload", id });
    const meta = db.map.get(upload) orelse return failure(a, .not_found, "NoSuchUpload");
    if (!eq(meta.data, k)) return failure(a, .not_found, "NoSuchUpload");
    const prefix = try join(a, &.{ "part", id, "" });
    if (m == .PUT) {
        const num = try std.fmt.parseInt(u16, try param(a, q, "partNumber"), 10);
        if (num == 0 or num > 10000) return error.Invalid;
        const part = try fmt(a, "{s}{d:0>5}", .{ prefix, num });
        try db.put(part, data, mime);
        return .{ .etag = try a.dupe(u8, db.map.get(part).?.etag()) };
    }
    var out: Io.Writer.Allocating = .init(a);
    if (m == .GET) {
        try out.writer.writeAll("<ListPartsResult>");
        for (try db.keys(a, prefix)) |key| {
            const part = db.map.get(key).?;
            try out.writer.print("<Part><PartNumber>{d}</PartNumber><ETag>{s}</ETag><Size>{d}</Size></Part>", .{ try std.fmt.parseInt(u16, key[prefix.len..], 10), part.etag(), part.data.len });
        }
        try out.writer.writeAll("</ListPartsResult>");
        return .{ .body = out.written() };
    }
    var res = Response{ .status = .no_content };
    if (m == .POST) {
        var pieces = std.mem.splitSequence(u8, data, "<Part>");
        _ = pieces.first();
        var prev: u16 = 0;
        var md5 = std.crypto.hash.Md5.init(.{});
        var count: usize = 0;
        while (pieces.next()) |piece| {
            const num = try std.fmt.parseInt(u16, try element(piece, "PartNumber"), 10);
            if (num <= prev) return failure(a, .bad_request, "InvalidPartOrder");
            prev = num;
            const part = db.map.get(try fmt(a, "{s}{d:0>5}", .{ prefix, num })) orelse return failure(a, .bad_request, "InvalidPart");
            const tag = std.mem.trim(u8, try element(piece, "ETag"), " \"\n\r");
            if (!eq(tag, part.tag[1..33])) return failure(a, .bad_request, "InvalidPart");
            if (out.written().len + part.data.len > 64 * 1024 * 1024) return error.Invalid;
            try out.writer.writeAll(part.data);
            var digest: [16]u8 = undefined;
            _ = try std.fmt.hexToBytes(&digest, tag);
            md5.update(&digest);
            count += 1;
        }
        if (count == 0) return error.Invalid;
        var digest: [16]u8 = undefined;
        md5.final(&digest);
        const tag = try fmt(a, "\"{s}-{d}\"", .{ std.fmt.bytesToHex(digest, .lower), count });
        try db.put(k, out.written(), meta.mime);
        db.remove(try join(a, &.{ "tags", k }));
        try db.map.getPtr(k).?.setTag(tag);
        res = .{ .body = try fmt(a, "<CompleteMultipartUploadResult><ETag>{s}</ETag></CompleteMultipartUploadResult>", .{tag}) };
    } else if (m != .DELETE) return error.Invalid;
    try removePrefix(db, a, prefix);
    db.remove(upload);
    return res;
}
fn s3(db: *Store, a: A, m: std.http.Method, path: S, q: S, body: S, mime: S, opts: ObjectOptions) !Response {
    var parts = std.mem.splitScalar(u8, path, '/');
    const bucket = parts.first();
    const key = parts.rest();
    const b = try join(a, &.{ "bucket", bucket });
    const prefix = try join(a, &.{ "s3", bucket, "" });
    const k = try join(a, &.{ "s3", bucket, key });
    if (bucket.len == 0 and path.len > 0) return error.Invalid;
    if (bucket.len > 0 and key.len == 0 and has(q, "tagging")) {
        if (db.get(b) == null) return failure(a, .not_found, "NoSuchBucket");
        const t = try join(a, &.{ "btags", bucket });
        switch (m) {
            .PUT => {
                _ = try element(body, "TagSet");
                try db.save(t, body);
                return .{};
            },
            .GET => return .{ .body = try a.dupe(u8, db.get(t) orelse return failure(a, .not_found, "NoSuchTagSet")) },
            .DELETE => {
                db.remove(t);
                return .{ .status = .no_content };
            },
            else => return error.Invalid,
        }
    }
    if (bucket.len > 0 and key.len == 0 and m == .PUT) {
        try db.save(b, "");
        return .{};
    }
    if (bucket.len > 0 and db.get(b) == null) return failure(a, .not_found, "NoSuchBucket");
    if (key.len == 0) {
        if (m == .HEAD) return .{};
        if (m == .GET and has(q, "location")) return .{ .body = "<LocationConstraint/>" };
        if (m == .GET and has(q, "versioning")) return .{ .body = "<VersioningConfiguration/>" };
        if (m == .GET and has(q, "uploads")) {
            var doc: Io.Writer.Allocating = .init(a);
            try doc.writer.writeAll("<ListMultipartUploadsResult>");
            for (try db.keys(a, "upload/")) |id| {
                const name = db.get(id).?;
                if (starts(name, prefix)) try doc.writer.print("<Upload><Key>{s}</Key><UploadId>{s}</UploadId></Upload>", .{ try xml(a, name[prefix.len..]), id[7..] });
            }
            try doc.writer.writeAll("</ListMultipartUploadsResult>");
            return .{ .body = doc.written() };
        }
        if (bucket.len > 0 and m == .DELETE) {
            if ((try db.keys(a, prefix)).len > 0) return failure(a, .conflict, "BucketNotEmpty");
            db.remove(try join(a, &.{ "btags", bucket }));
            db.remove(b);
            return .{ .status = .no_content };
        }
        if (m != .GET) return error.Invalid;
        var w: Io.Writer.Allocating = .init(a);
        const out = &w.writer;
        if (bucket.len == 0) {
            try out.writeAll("<ListAllMyBucketsResult><Buckets>");
            for (try db.keys(a, "bucket/")) |name| try out.print("<Bucket><Name>{s}</Name></Bucket>", .{try xml(a, name[7..])});
            try out.writeAll("</Buckets></ListAllMyBucketsResult>");
        } else {
            const p = try param(a, q, "prefix");
            const keys = try db.keys(a, try std.mem.concat(a, u8, &.{ prefix, p }));
            try out.print("<ListBucketResult><Name>{s}</Name><IsTruncated>false</IsTruncated><KeyCount>{d}</KeyCount>", .{ try xml(a, bucket), keys.len });
            for (keys) |name| {
                const v = db.map.get(name).?;
                try out.print("<Contents><Key>{s}</Key><Size>{d}</Size><ETag>{s}</ETag></Contents>", .{ try xml(a, name[prefix.len..]), v.data.len, v.etag() });
            }
            try out.writeAll("</ListBucketResult>");
        }
        return .{ .body = w.written() };
    }
    const tags = try join(a, &.{ "tags", k });
    if (has(q, "tagging")) {
        if (db.get(k) == null) return failure(a, .not_found, "NoSuchKey");
        switch (m) {
            .PUT => {
                _ = try element(body, "TagSet");
                try db.save(tags, body);
                return .{};
            },
            .GET => return .{ .body = try a.dupe(u8, db.get(tags) orelse "<Tagging><TagSet></TagSet></Tagging>") },
            .DELETE => {
                db.remove(tags);
                return .{ .status = .no_content };
            },
            else => return error.Invalid,
        }
    }
    var payload = body;
    var typ = mime;
    if (m == .PUT and opts.copy.len > 0) {
        const source = try decode(a, std.mem.trimStart(u8, opts.copy, "/"), false);
        const src = db.map.get(try join(a, &.{ "s3", source })) orelse return failure(a, .not_found, "NoSuchKey");
        payload = src.data;
        typ = src.mime;
    }
    if (has(q, "uploads") or has(q, "uploadId")) return multipart(db, a, m, k, q, payload, typ);
    switch (m) {
        .PUT => {
            try db.put(k, payload, typ);
            db.remove(tags);
        },
        .GET, .HEAD => {},
        .DELETE => {
            db.remove(tags);
            db.remove(k);
            return .{ .status = .no_content };
        },
        else => return error.Invalid,
    }
    const v = db.map.get(k) orelse return failure(a, .not_found, "NoSuchKey");
    if (m == .PUT and opts.copy.len > 0) return .{ .body = try fmt(a, "<CopyObjectResult><ETag>{s}</ETag></CopyObjectResult>", .{v.etag()}) };
    if (m != .PUT and (eq(opts.none, v.etag()) or eq(opts.none, "*"))) return .{ .status = .not_modified };
    var res = if (m != .PUT and opts.range.len > 0) rangeResponse(a, v.data, opts.range) catch return failure(a, @enumFromInt(416), "InvalidRange") else Response{ .body = if (m == .PUT) "" else try a.dupe(u8, v.data) };
    res.mime = try a.dupe(u8, v.mime);
    res.etag = try a.dupe(u8, v.etag());
    return res;
}
const ObjectOptions = struct { range: S = "", copy: S = "", none: S = "" };
const Request = struct {
    method: std.http.Method,
    target: S,
    invocation: S = "",
    opts: ObjectOptions = .{},
    op: S = "",
    mime: S = "application/octet-stream",
    body: S = "",
    fn route(r: Request, db: *Store, a: A, io: Io) !Response {
        var url = std.mem.splitScalar(u8, r.target, '?');
        const raw = url.first();
        if (!starts(raw, "/")) return error.Invalid;
        const path = try decode(a, raw[1..], false);
        try db.mutex.lock(io);
        defer db.mutex.unlock(io);
        if (starts(path, "2015-03-31/")) return lambda(db, a, r.method, path, r.body, r.invocation) catch jerr(a, "InvalidParameterValueException");
        if (starts(path, "sqs/")) return sqs(db, a, io, path, if (r.body.len > 0) r.body else url.rest());
        if (r.method == .POST and (r.op.len > 0 or starts(path, "s3vectors/"))) {
            const response = aws(db, a, path, r.op, r.body, io) catch |err| switch (err) {
                error.OutOfMemory, error.StoreFull => return err,
                else => return jerr(a, "ValidationException"),
            };
            db.flush(io, a) catch |err| {
                std.log.err("snapshot failed: {s}", .{@errorName(err)});
                return failure(a, .internal_server_error, "SnapshotFailed");
            };
            return response;
        }
        return s3(db, a, r.method, path, url.rest(), r.body, r.mime, r.opts);
    }
};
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
        var req = try server.receiveHead();
        var r = Request{ .method = req.head.method, .target = try a.dupe(u8, req.head.target) };
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "x-amz-invocation-type")) r.invocation = try a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "range")) r.opts.range = try a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "x-amz-copy-source")) r.opts.copy = try a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "if-none-match")) r.opts.none = try a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "x-amz-target")) r.op = try a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) r.mime = try a.dupe(u8, h.value);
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
        const res = r.route(db, a, io) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.StoreFull => try failure(a, .service_unavailable, "StoreFull"),
            else => try failure(a, .bad_request, "InvalidRequest"),
        };
        const headers = [_]std.http.Header{ .{ .name = "content-type", .value = res.mime }, .{ .name = "etag", .value = res.etag orelse "" }, .{ .name = "content-range", .value = res.range orelse "" } };
        try req.respond(res.body, .{ .status = res.status, .extra_headers = headers[0..if (res.etag == null) @as(usize, 1) else if (res.range == null) @as(usize, 2) else 3] });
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
    var snapshot: ?S = null;
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        if (i + 1 >= args.len) return error.MissingArgument;
        const value = args[i + 1];
        if (eq(args[i], "-addr") and starts(value, "127.0.0.1:")) {
            port = try std.fmt.parseInt(u16, value[10..], 10);
        } else if (eq(args[i], "-data-dir") and value.len > 0) {
            try Io.Dir.cwd().createDirPath(io, value);
            snapshot = try join(init.arena.allocator(), &.{ value, "flocizig-v1.json" });
        } else return error.InvalidArgument;
    }
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var db = Store{ .port = port };
    defer db.deinit();
    try db.save("bus/default", "{\"Name\":\"default\",\"Arn\":\"arn:aws:events:us-east-1:123456789012:event-bus/default\"}");
    db.snapshot = snapshot;
    try db.restore(io);
    var group: Io.Group = .init;
    defer group.cancel(io);
    std.debug.print("flocizig listening on 127.0.0.1:{d}\n", .{port});
    while (true) {
        const stream = try server.accept(io);
        db.slots.waitUncancelable(io);
        group.concurrent(io, client, .{ io, &db, stream }) catch {
            db.slots.post(io);
            stream.close(io);
        };
    }
}

fn parse(a: A, s: S) !V {
    // Bound recursion when re-serializing dynamically typed JSON.
    var depth: usize = 0;
    var quoted = false;
    var escape = false;
    for (s) |c| {
        if (escape) {
            escape = false;
            continue;
        }
        if (quoted and c == '\\') {
            escape = true;
            continue;
        }
        if (c == '"') quoted = !quoted;
        if (quoted) continue;
        if (c == '[' or c == '{') depth += 1;
        if (depth > 64) return error.Invalid;
        if (c == ']' or c == '}') depth -|= 1;
    }
    return std.json.parseFromSliceLeaky(V, a, s, .{});
}
fn encode(a: A, v: anytype) !S {
    return std.json.Stringify.valueAlloc(a, v, .{});
}
fn field(v: V, name: S) !V {
    if (v != .object) return error.Invalid;
    return v.object.get(name) orelse error.Invalid;
}
fn str(v: V, name: S) !S {
    const x = try field(v, name);
    if (x != .string or x.string.len == 0) return error.Invalid;
    return x.string;
}
fn nameOf(v: V, name: S) !S {
    const s = try str(v, name);
    if (std.mem.findScalar(u8, s, '/') != null) return error.Invalid;
    return s;
}
fn array(v: V, name: S) ![]V {
    const x = try field(v, name);
    if (x != .array) return error.Invalid;
    return x.array.items;
}
fn json(a: A, value: anytype) !Response {
    return .{ .body = try encode(a, value), .mime = "application/x-amz-json-1.0" };
}
fn jerr(a: A, code: S) !Response {
    var res = try json(a, .{ .__type = code, .message = code });
    res.status = .bad_request;
    return res;
}
fn missing(a: A) !Response {
    return jerr(a, "ResourceNotFoundException");
}
fn unknown(a: A) !Response {
    return jerr(a, "UnknownOperationException");
}
fn empty() Response {
    return .{ .body = "{}", .mime = "application/x-amz-json-1.0" };
}
fn dynamo(db: *Store, a: A, op: S, v: V) !Response {
    const table = try nameOf(v, "TableName");
    if (table.len < 3 or table.len > 255) return error.Invalid;
    const k = try join(a, &.{ "ddb", table });
    if (eq(op, "CreateTable")) {
        if (db.get(k) != null) return jerr(a, "ResourceInUseException");
        const schema = try array(v, "KeySchema");
        var hash: ?S = null;
        var range: ?S = null;
        for (schema) |attr| {
            const t = try str(attr, "KeyType");
            const n = try str(attr, "AttributeName");
            if (eq(t, "HASH") and hash == null) hash = n else if (eq(t, "RANGE") and range == null) range = n else return error.Invalid;
        }
        const keys = [_]S{ hash orelse return error.Invalid, range orelse "" };
        for (keys) |name| {
            if (name.len == 0) continue;
            for (try array(v, "AttributeDefinitions")) |def| {
                if (eq(try str(def, "AttributeName"), name)) break;
            } else return error.Invalid;
        }
        try db.save(k, try encode(a, keys));
        return json(a, .{ .TableDescription = .{ .TableName = table, .TableStatus = "ACTIVE", .KeySchema = schema } });
    }
    const schema = try parse(a, db.get(k) orelse return missing(a));
    const put = eq(op, "PutItem");
    if (!put and !eq(op, "UpdateItem") and !eq(op, "GetItem") and !eq(op, "DeleteItem")) return unknown(a);
    if (v.object.contains("ConditionExpression") or v.object.contains("Expected")) return error.Invalid;
    const item = try field(v, if (put) "Item" else "Key");
    var keys = [_]V{ .null, .null };
    for (schema.array.items, 0..) |name, i| {
        if (name.string.len == 0) continue;
        const val = try field(item, name.string);
        if (val != .object or val.object.count() != 1) return error.Invalid;
        keys[i] = val;
    }
    const id = try join(a, &.{ "item", table, try encode(a, keys) });
    if (eq(op, "UpdateItem")) {
        var updated = if (db.get(id)) |data| try parse(a, data) else item;
        const expr = try str(v, "UpdateExpression");
        const set = starts(expr, "SET ");
        if (!set and !starts(expr, "REMOVE ")) return error.Invalid;
        var fields = std.mem.splitScalar(u8, expr[if (set) @as(usize, 4) else 7..], ',');
        while (fields.next()) |part| {
            var pair = std.mem.splitScalar(u8, part, '=');
            const label = std.mem.trim(u8, pair.first(), " ");
            const attr = if (starts(label, "#")) try str(try field(v, "ExpressionAttributeNames"), label) else label;
            if (attr.len == 0 or std.mem.findAny(u8, attr, ".[] ") != null) return error.Invalid;
            for (schema.array.items) |name| if (eq(attr, name.string)) return error.Invalid;
            if (set) {
                const val = try field(try field(v, "ExpressionAttributeValues"), std.mem.trim(u8, pair.rest(), " "));
                if (val != .object or val.object.count() != 1) return error.Invalid;
                try updated.object.put(a, attr, val);
            } else {
                if (pair.rest().len > 0) return error.Invalid;
                _ = updated.object.swapRemove(attr);
            }
        }
        const rv = str(v, "ReturnValues") catch "NONE";
        if (!eq(rv, "ALL_NEW") and !eq(rv, "NONE")) return error.Invalid;
        try db.save(id, try encode(a, updated));
        return if (eq(rv, "ALL_NEW")) json(a, .{ .Attributes = updated }) else empty();
    }
    if (put) try db.save(id, try encode(a, item)) else if (eq(op, "DeleteItem")) db.remove(id) else if (db.get(id)) |data| {
        return .{ .mime = "application/x-amz-json-1.0", .body = try fmt(a, "{{\"Item\":{s}}}", .{data}) };
    }
    return empty();
}
fn aws(db: *Store, a: A, path: S, target: S, body: S, io: Io) !Response {
    const op = if (std.mem.findScalarLast(u8, target, '.')) |pos| target[pos + 1 ..] else target;
    const v = try parse(a, body);
    if (eq(path, "ddb/")) return dynamo(db, a, op, v);
    if (eq(path, "eventbridge/")) return events(db, a, op, v);
    if (eq(path, "kinesis/")) {
        var res = try kinesis(db, a, op, v);
        res.mime = "application/x-amz-json-1.1";
        return res;
    }
    if (eq(path, "sfn/")) return states(db, a, op, v, Io.Timestamp.now(io, .real).toSeconds());
    if (starts(path, "s3vectors/")) return vectors(db, a, if (op.len > 0) op else path[10..], v);
    return unknown(a);
}

fn next(db: *Store, a: A) !S {
    db.id = try std.math.add(u64, db.id, 1);
    return fmt(a, "{d:0>20}", .{db.id});
}
fn suffix(s: S, sep: u8) S {
    return if (std.mem.findScalarLast(u8, s, sep)) |i| s[i + 1 ..] else s;
}
fn list(db: *Store, a: A, prefix: S) ![]V {
    const keys = try db.keys(a, prefix);
    const result = try a.alloc(V, keys.len);
    for (keys, result) |k, *v| v.* = try parse(a, db.get(k).?);
    return result;
}
fn lambda(db: *Store, a: A, m: std.http.Method, path: S, body: S, invocation: S) !Response {
    const base = "2015-03-31/functions";
    if (eq(path, base)) {
        if (m == .GET) return json(a, .{ .Functions = try list(db, a, "fn/") });
        if (m != .POST) return error.Invalid;
        const v = try parse(a, body);
        const n = try nameOf(v, "FunctionName");
        const runtime = try str(v, "Runtime");
        if (!eq(runtime, "floci/echo")) return error.Invalid;
        const zip = try str(try field(v, "Code"), "ZipFile");
        const decoder = std.base64.standard.Decoder;
        const raw = try a.alloc(u8, try decoder.calcSizeForSlice(zip));
        try decoder.decode(raw, zip);
        const end = std.mem.findLast(u8, raw, &std.zip.end_record_sig) orelse return error.Invalid;
        if (raw.len - end < 22 or !starts(raw, &std.zip.local_file_header_sig) or std.mem.find(u8, raw[0..end], &std.zip.central_file_header_sig) == null) return error.Invalid;
        const k = try join(a, &.{ "fn", n });
        if (db.get(k) != null) return jerr(a, "ResourceConflictException");
        const arn = try fmt(a, "arn:aws:lambda:us-east-1:123456789012:function:{s}", .{n});
        var res = try json(a, .{ .FunctionName = n, .FunctionArn = arn, .Runtime = runtime, .Handler = str(v, "Handler") catch "main.handler", .State = "Active" });
        try db.save(k, res.body);
        errdefer db.remove(k);
        try db.save(try join(a, &.{ "code", k }), raw);
        res.status = .created;
        return res;
    }
    if (!starts(path, base ++ "/")) return missing(a);
    var parts = std.mem.splitScalar(u8, path[base.len + 1 ..], '/');
    const k = try join(a, &.{ "fn", parts.first() });
    const data = db.get(k) orelse return missing(a);
    if (m == .POST and eq(parts.rest(), "invocations")) {
        if (body.len > 6 * 1024 * 1024) return .{ .status = @enumFromInt(413) };
        if (eq(invocation, "DryRun")) return .{ .status = .no_content };
        if (eq(invocation, "Event")) return .{ .status = .accepted };
        if (invocation.len > 0 and !eq(invocation, "RequestResponse")) return error.Invalid;
        return .{ .mime = "application/json", .body = body };
    }
    const codekey = try join(a, &.{ "code", k });
    if (m == .GET and eq(parts.rest(), "code")) return .{ .mime = "application/zip", .body = try a.dupe(u8, db.get(codekey) orelse return missing(a)) };
    if (parts.rest().len > 0) return missing(a);
    if (m == .GET) return json(a, .{ .Configuration = try parse(a, data) });
    if (m == .DELETE) {
        db.remove(codekey);
        db.remove(k);
        return .{ .status = .no_content };
    }
    return error.Invalid;
}
fn sqs(db: *Store, a: A, io: Io, path: S, q: S) !Response {
    const op = try param(a, q, "Action");
    const url = try param(a, q, "QueueUrl");
    const n = if (eq(op, "CreateQueue") or eq(op, "GetQueueUrl")) try param(a, q, "QueueName") else suffix(if (url.len > 0) url else path, '/');
    if (n.len == 0 or n.len > 80 or std.mem.findScalar(u8, n, '/') != null) return error.Invalid;
    const k = try join(a, &.{ "queue", n });
    const prefix = try join(a, &.{ "msg", n, "" });
    var result: S = "";
    if (eq(op, "CreateQueue")) try db.save(k, "");
    if (db.get(k) == null) return failure(a, .bad_request, "AWS.SimpleQueueService.NonExistentQueue");
    if (eq(op, "CreateQueue") or eq(op, "GetQueueUrl")) {
        result = try fmt(a, "<QueueUrl>http://127.0.0.1:{d}/sqs/123456789012/{s}</QueueUrl>", .{ db.port, try xml(a, n) });
    } else if (eq(op, "SendMessage")) {
        const body = try param(a, q, "MessageBody");
        if (body.len == 0) return error.Invalid;
        const id = try next(db, a);
        var digest: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(body, &digest, .{});
        try db.save(try std.mem.concat(a, u8, &.{ prefix, id }), body);
        result = try fmt(a, "<MessageId>{s}</MessageId><MD5OfMessageBody>{s}</MD5OfMessageBody>", .{ id, std.fmt.bytesToHex(digest, .lower) });
    } else if (eq(op, "ReceiveMessage") or eq(op, "GetQueueAttributes")) {
        const now = Io.Timestamp.now(io, .awake).toSeconds();
        const timeout = std.fmt.parseInt(u16, try param(a, q, "VisibilityTimeout"), 10) catch 30;
        var count: usize = 0;
        for (try db.keys(a, prefix)) |key| {
            const receipt = try join(a, &.{ "receipt", key });
            if (db.get(receipt)) |ts| if (try std.fmt.parseInt(i64, ts, 10) > now) continue;
            count += 1;
            if (eq(op, "ReceiveMessage")) {
                const id = key[prefix.len..];
                result = try fmt(a, "<Message><MessageId>{s}</MessageId><ReceiptHandle>{s}</ReceiptHandle><Body>{s}</Body></Message>", .{ id, id, try xml(a, db.get(key).?) });
                try db.save(receipt, try fmt(a, "{d}", .{now + timeout}));
                break;
            }
        }
        if (eq(op, "GetQueueAttributes")) result = try fmt(a, "<Attribute><Name>ApproximateNumberOfMessages</Name><Value>{d}</Value></Attribute>", .{count});
    } else if (eq(op, "DeleteMessage")) {
        const id = try param(a, q, "ReceiptHandle");
        const key = try std.mem.concat(a, u8, &.{ prefix, id });
        const receipt = try join(a, &.{ "receipt", key });
        if (db.get(receipt) == null) return failure(a, .bad_request, "ReceiptHandleIsInvalid");
        db.remove(receipt);
        db.remove(key);
    } else return error.Invalid;
    return .{ .body = try fmt(a, "<{s}Response><{s}Result>{s}</{s}Result></{s}Response>", .{ op, op, result, op, op }) };
}
fn events(db: *Store, a: A, op: S, v: V) !Response {
    if (eq(op, "ListEventBuses")) return json(a, .{ .EventBuses = try list(db, a, "bus/") });
    const bus = if (std.mem.endsWith(u8, op, "EventBus")) try nameOf(v, "Name") else if (v == .object and v.object.contains("EventBusName")) try nameOf(v, "EventBusName") else "default";
    const key = try join(a, &.{ "bus", bus });
    const prefix = try join(a, &.{ "rule", bus, "" });
    if (eq(op, "CreateEventBus")) {
        if (db.get(key) != null) return jerr(a, "ResourceAlreadyExistsException");
        const arn = try fmt(a, "arn:aws:events:us-east-1:123456789012:event-bus/{s}", .{bus});
        try db.save(key, try encode(a, .{ .Name = bus, .Arn = arn }));
        return json(a, .{ .EventBusArn = arn });
    }
    const data = db.get(key) orelse return missing(a);
    if (eq(op, "DescribeEventBus")) return json(a, try parse(a, data));
    if (eq(op, "DeleteEventBus")) {
        if (eq(bus, "default") or (try db.keys(a, prefix)).len > 0) return error.Invalid;
        db.remove(key);
        return empty();
    }
    if (eq(op, "ListRules")) return json(a, .{ .Rules = try list(db, a, prefix) });
    const name = try nameOf(v, "Name");
    const rule = try std.mem.concat(a, u8, &.{ prefix, name });
    if (eq(op, "PutRule")) {
        var obj = v;
        const id = if (eq(bus, "default")) name else try join(a, &.{ bus, name });
        const arn = try fmt(a, "arn:aws:events:us-east-1:123456789012:rule/{s}", .{id});
        try obj.object.put(a, "Arn", .{ .string = arn });
        if (!obj.object.contains("State")) try obj.object.put(a, "State", .{ .string = "ENABLED" });
        try db.save(rule, try encode(a, obj));
        return json(a, .{ .RuleArn = arn });
    }
    var obj = try parse(a, db.get(rule) orelse return missing(a));
    if (eq(op, "DescribeRule")) return json(a, obj);
    if (eq(op, "DeleteRule")) db.remove(rule) else if (eq(op, "DisableRule") or eq(op, "EnableRule")) {
        try obj.object.put(a, "State", .{ .string = if (eq(op, "EnableRule")) "ENABLED" else "DISABLED" });
        try db.save(rule, try encode(a, obj));
    } else return unknown(a);
    return empty();
}

fn number(v: V, name: S, min: i64, max: i64) !usize {
    const x = try field(v, name);
    if (x != .integer or x.integer < min or x.integer > max) return error.Invalid;
    return @intCast(x.integer);
}
fn optionalNumber(v: V, name: S, default: usize, max: i64) !usize {
    if (v == .object and !v.object.contains(name)) return default;
    return number(v, name, 1, max);
}
fn removePrefix(db: *Store, a: A, prefix: S) !void {
    for (try db.keys(a, prefix)) |k| db.remove(k);
}
fn shardId(a: A, i: usize) !S {
    return fmt(a, "shardId-{d:0>12}", .{i});
}
fn putRecord(db: *Store, a: A, n: S, count: usize, v: V) !V {
    const key = try str(v, "PartitionKey");
    const data = try str(v, "Data");
    const id = try next(db, a);
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(key, &digest, .{});
    const hash = std.mem.readInt(u128, &digest, .big);
    const idx: usize = @intCast((@as(u256, hash) * count) >> 128);
    const shard = try shardId(a, idx);
    // Flocigo serializes the UTF-8 request Data as a Go []byte.
    const enc = std.base64.standard.Encoder;
    const bytes = try a.alloc(u8, enc.calcSize(data.len));
    const record = try encode(a, .{ .PartitionKey = key, .Data = enc.encode(bytes, data), .SequenceNumber = id });
    try db.save(try join(a, &.{ "record", n, shard, id }), record);
    return parse(a, try encode(a, .{ .ShardId = shard, .SequenceNumber = id }));
}
fn kinesis(db: *Store, a: A, op: S, v: V) !Response {
    if (eq(op, "ListStreams")) {
        const names = try db.keys(a, "stream/");
        for (names) |*name| name.* = name.*[7..];
        return json(a, .{ .StreamNames = names, .HasMoreStreams = false });
    }
    if (eq(op, "GetRecords")) {
        const token = try str(v, "ShardIterator");
        const cur = try parse(a, token);
        const n = try nameOf(cur, "stream");
        const shard = try nameOf(cur, "shard");
        if (db.get(try join(a, &.{ "stream", n })) == null) return missing(a);
        const p = try join(a, &.{ "record", n, shard, "" });
        const limit = try optionalNumber(v, "Limit", 10000, 10000);
        var last = try str(cur, "after");
        var items: std.ArrayList(V) = .empty;
        for (try db.keys(a, p)) |key| {
            if (std.mem.order(u8, key[p.len..], last) != .gt) continue;
            try items.append(a, try parse(a, db.get(key).?));
            last = key[p.len..];
            if (items.items.len == limit) break;
        }
        const token_out = try encode(a, .{ .stream = n, .shard = shard, .after = last });
        return json(a, .{ .Records = items.items, .ShardIterator = token_out, .NextShardIterator = token_out, .MillisBehindLatest = 0 });
    }
    const n = try nameOf(v, "StreamName");
    const k = try join(a, &.{ "stream", n });
    if (eq(op, "CreateStream")) {
        if (db.get(k) != null) return jerr(a, "ResourceInUseException");
        try db.save(k, try encode(a, try optionalNumber(v, "ShardCount", 1, 1024)));
        return empty();
    }
    const count = try std.fmt.parseInt(usize, db.get(k) orelse return missing(a), 10);
    const retention = try join(a, &.{ "retention", n });
    const hours = try std.fmt.parseInt(usize, db.get(retention) orelse "24", 10);
    if (eq(op, "IncreaseStreamRetentionPeriod") or eq(op, "DecreaseStreamRetentionPeriod")) {
        try db.save(retention, try encode(a, try optionalNumber(v, "RetentionPeriodHours", 24, 8760)));
        return empty();
    }
    // These three operations are informational stubs in Flocigo.
    if (eq(op, "SplitShard")) return json(a, .{ .ShardId = try str(v, "ShardId") });
    if (eq(op, "MergeShards")) return empty();
    if (eq(op, "UpdateShardCount")) return json(a, .{ .CurrentShardCount = count });
    if (eq(op, "DeleteStream")) {
        db.remove(retention);
        try removePrefix(db, a, try join(a, &.{ "record", n, "" }));
        db.remove(k);
        return empty();
    }
    if (eq(op, "PutRecord")) return json(a, try putRecord(db, a, n, count, v));
    if (eq(op, "PutRecords")) {
        const records = try array(v, "Records");
        if (records.len > 500) return error.Invalid;
        const result = try a.alloc(V, records.len);
        for (records, result) |rec, *out| out.* = try putRecord(db, a, n, count, rec);
        return json(a, .{ .Records = result, .FailedRecordCount = 0 });
    }
    if (eq(op, "GetShardIterator")) {
        const shard = try nameOf(v, "ShardId");
        const kind = try str(v, "ShardIteratorType");
        const after = if (eq(kind, "LATEST")) try fmt(a, "{d:0>20}", .{db.id}) else if (eq(kind, "TRIM_HORIZON")) "0" else if (eq(kind, "AFTER_SEQUENCE_NUMBER")) try str(v, "StartingSequenceNumber") else return error.Invalid;
        return json(a, .{ .ShardIterator = try encode(a, .{ .stream = n, .shard = shard, .after = after }) });
    }
    const arn = try fmt(a, "arn:aws:kinesis:us-east-1:123456789012:stream/{s}", .{n});
    if (eq(op, "DescribeStreamSummary")) return json(a, .{ .StreamDescriptionSummary = .{ .StreamName = n, .StreamARN = arn, .StreamStatus = "ACTIVE", .RetentionPeriodHours = hours, .OpenShardCount = count } });
    const shards = try a.alloc(V, count);
    for (shards, 0..) |*shard, i| shard.* = try parse(a, try encode(a, .{ .ShardId = try shardId(a, i) }));
    if (eq(op, "ListShards")) return json(a, .{ .Shards = shards });
    if (eq(op, "DescribeStream")) return json(a, .{ .StreamDescription = .{ .StreamName = n, .StreamARN = arn, .Shards = shards, .StreamStatus = "ACTIVE", .RetentionPeriodHours = hours, .HasMoreShards = false } });
    return unknown(a);
}
fn states(db: *Store, a: A, op: S, v: V, now: i64) !Response {
    if (eq(op, "ListStateMachines")) return json(a, .{ .stateMachines = try list(db, a, "machine/") });
    if (eq(op, "DescribeExecution") or eq(op, "StopExecution")) {
        const key = try join(a, &.{ "exec", try nameOf(v, "executionArn") });
        const ex = try parse(a, db.get(key) orelse return missing(a));
        if (eq(op, "StopExecution")) return jerr(a, "ExecutionNotRunning");
        return json(a, ex);
    }
    if (eq(op, "CreateStateMachine")) {
        const n = try nameOf(v, "name");
        const arn = try fmt(a, "arn:aws:states:us-east-1:123456789012:stateMachine:{s}", .{n});
        const key = try join(a, &.{ "machine", arn });
        if (db.get(key) != null) return jerr(a, "StateMachineAlreadyExists");
        const def = try str(v, "definition");
        const doc = try parse(a, def);
        _ = try field(try field(doc, "States"), try str(doc, "StartAt"));
        try db.save(key, try encode(a, .{ .stateMachineArn = arn, .name = n, .definition = def, .status = "ACTIVE", .creationDate = now }));
        return json(a, .{ .stateMachineArn = arn, .creationDate = now });
    }
    const arn = try nameOf(v, "stateMachineArn");
    const key = try join(a, &.{ "machine", arn });
    const machine = try parse(a, db.get(key) orelse return missing(a));
    if (eq(op, "DescribeStateMachine")) return json(a, machine);
    if (eq(op, "DeleteStateMachine")) {
        db.remove(key);
        return empty();
    }
    if (eq(op, "ListExecutions")) {
        var result: std.ArrayList(V) = .empty;
        for (try list(db, a, "exec/")) |ex| if (eq(try str(ex, "stateMachineArn"), arn)) {
            try result.append(a, ex);
        };
        return json(a, .{ .executions = result.items });
    }
    if (!eq(op, "StartExecution")) return unknown(a);
    const n = if (v.object.contains("name")) try nameOf(v, "name") else try next(db, a);
    const id = try fmt(a, "arn:aws:states:us-east-1:123456789012:execution:{s}:{s}", .{ try str(machine, "name"), n });
    const k = try join(a, &.{ "exec", id });
    if (db.get(k) != null) return jerr(a, "ExecutionAlreadyExists");
    const doc = try parse(a, try str(machine, "definition"));
    var current = try str(doc, "StartAt");
    const input = str(v, "input") catch "{}";
    _ = try parse(a, input);
    var output: S = input;
    var status: S = "SUCCEEDED";
    for (0..1024) |_| {
        const state = try field(try field(doc, "States"), current);
        const kind = try str(state, "Type");
        if (eq(kind, "Succeed")) break;
        if (eq(kind, "Fail")) {
            status = "FAILED";
            break;
        }
        if (eq(kind, "Choice")) {
            const obj = try parse(a, output);
            const choices = try array(state, "Choices");
            for (choices) |choice| {
                const variable = try str(choice, "Variable");
                if (!starts(variable, "$.")) return error.Invalid;
                const val = field(obj, variable[2..]) catch continue;
                var matched = false;
                inline for (.{ "Equals", "StringEquals", "NumericEquals", "BooleanEquals" }) |label| {
                    if (choice.object.get(label)) |expected| matched = eq(try encode(a, val), try encode(a, expected));
                }
                if (matched) {
                    current = try str(choice, "Next");
                    break;
                }
            } else current = try str(state, "Default");
            continue;
        }
        if (!eq(kind, "Pass") and !eq(kind, "Task") and !eq(kind, "Map") and !eq(kind, "Parallel")) return jerr(a, "UnsupportedState");
        if (state.object.get("Result")) |result| output = try encode(a, result);
        if (state.object.get("End")) |end| if (end == .bool and end.bool) break;
        current = try str(state, "Next");
    } else return jerr(a, "ExecutionLimitExceeded");
    try db.save(k, try encode(a, .{ .executionArn = id, .stateMachineArn = arn, .name = n, .status = status, .input = input, .output = output, .startDate = now, .endDate = now }));
    return json(a, .{ .executionArn = id, .startDate = now });
}
fn components(a: A, v: V, dim: usize) ![]f64 {
    const values = try array(v, "float32");
    if (values.len != dim) return error.Invalid;
    const result = try a.alloc(f64, dim);
    for (values, result) |x, *out| {
        out.* = switch (x) {
            .integer => @floatFromInt(x.integer),
            .float => x.float,
            else => return error.Invalid,
        };
        if (!std.math.isFinite(out.*) or @abs(out.*) > std.math.floatMax(f32)) return error.Invalid;
    }
    return result;
}
const Match = struct {
    key: S,
    distance: f64,
    fn less(_: void, x: Match, y: Match) bool {
        return if (x.distance == y.distance) std.mem.lessThan(u8, x.key, y.key) else x.distance < y.distance;
    }
};
fn vectors(db: *Store, a: A, op: S, v: V) !Response {
    if (eq(op, "ListVectorBuckets")) return json(a, .{ .vectorBuckets = try list(db, a, "vb/") });
    const b = try nameOf(v, "vectorBucketName");
    const bucket = try join(a, &.{ "vb", b });
    if (eq(op, "CreateVectorBucket")) {
        if (db.get(bucket) != null) return jerr(a, "ConflictException");
        try db.save(bucket, try encode(a, .{ .vectorBucketName = b }));
        return empty();
    }
    const info = db.get(bucket) orelse return missing(a);
    const indices = try join(a, &.{ "vi", b, "" });
    if (eq(op, "GetVectorBucket")) return json(a, .{ .vectorBucket = try parse(a, info) });
    if (eq(op, "ListIndexes") or eq(op, "ListVectorIndexes")) return json(a, .{ .indexes = try list(db, a, indices) });
    if (eq(op, "DeleteVectorBucket")) {
        if ((try db.keys(a, indices)).len != 0) return jerr(a, "ConflictException");
        db.remove(bucket);
        return empty();
    }
    const n = try nameOf(v, "indexName");
    const index = try join(a, &.{ "vi", b, n });
    const prefix = try join(a, &.{ "vec", b, n, "" });
    if (eq(op, "CreateIndex") or eq(op, "CreateVectorIndex")) {
        if (db.get(index) != null) return jerr(a, "ConflictException");
        _ = try number(v, "dimension", 1, 4096);
        const metric = try str(v, "distanceMetric");
        if (!eq(metric, "cosine") and !eq(metric, "euclidean")) return error.Invalid;
        try db.save(index, try encode(a, v));
        return empty();
    }
    const config = try parse(a, db.get(index) orelse return missing(a));
    if (eq(op, "GetIndex") or eq(op, "GetVectorIndex")) return json(a, .{ .index = config });
    if (eq(op, "DeleteIndex") or eq(op, "DeleteVectorIndex")) {
        try removePrefix(db, a, prefix);
        db.remove(index);
        return empty();
    }
    const dim = try number(config, "dimension", 1, 4096);
    if (eq(op, "PutVectors")) {
        const items = try array(v, "vectors");
        for (items) |item| {
            _ = try str(item, "key");
            _ = try components(a, try field(item, "data"), dim);
        }
        for (items) |item| try db.save(try std.mem.concat(a, u8, &.{ prefix, try str(item, "key") }), try encode(a, item));
        return empty();
    }
    if (eq(op, "ListVectors")) return json(a, .{ .vectors = try list(db, a, prefix) });
    if (eq(op, "GetVectors") or eq(op, "DeleteVectors")) {
        var items: std.ArrayList(V) = .empty;
        for (try array(v, "keys")) |name| {
            if (name != .string) return error.Invalid;
            const k = try std.mem.concat(a, u8, &.{ prefix, name.string });
            if (eq(op, "DeleteVectors")) db.remove(k) else if (db.get(k)) |data| try items.append(a, try parse(a, data));
        }
        if (eq(op, "DeleteVectors")) return empty();
        return json(a, .{ .vectors = items.items });
    }
    if (eq(op, "QueryVectors") or eq(op, "SearchVectors")) {
        const query = try components(a, try field(v, "queryVector"), dim);
        const top = try optionalNumber(v, "topK", 10, 1000);
        const cosine = eq(try str(config, "distanceMetric"), "cosine");
        var matches: std.ArrayList(Match) = .empty;
        for (try list(db, a, prefix)) |item| {
            const data = try components(a, try field(item, "data"), dim);
            var dot: f64 = 0;
            var x2: f64 = 0;
            var y2: f64 = 0;
            var diff: f64 = 0;
            for (query, data) |x, y| {
                dot += x * y;
                x2 += x * x;
                y2 += y * y;
                diff += (x - y) * (x - y);
            }
            const distance = if (!cosine) @sqrt(diff) else if (x2 * y2 == 0) 1 else 1 - dot / @sqrt(x2 * y2);
            try matches.append(a, .{ .key = try str(item, "key"), .distance = distance });
        }
        std.mem.sort(Match, matches.items, {}, Match.less);
        return json(a, .{ .vectors = matches.items[0..@min(matches.items.len, top)] });
    }
    return unknown(a);
}

test "responses survive replacement and deletion, store owns request bytes" {
    var db = Store{};
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var original = "abc".*;
    _ = try s3(&db, a, .PUT, "test", "", "", "", .{});
    _ = try s3(&db, a, .PUT, "test/one", "", &original, "text/plain", .{});
    original[0] = 'x';
    const res = try s3(&db, a, .GET, "test/one", "", "", "", .{});
    _ = try s3(&db, a, .PUT, "test/one", "", "overwritten", "application/json", .{});
    _ = try s3(&db, a, .DELETE, "test/one", "", "", "", .{});
    try std.testing.expectEqualStrings("abc", res.body);
    try std.testing.expectEqualStrings("text/plain", res.mime);
    try std.testing.expectEqualStrings("\"900150983cd24fb0d6963f7d28e17f72\"", res.etag.?);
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
