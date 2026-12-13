const std = @import("std");
const c = @import("core.zig");
const Io = c.Io;
const A = c.A;
const S = c.S;
const fmt = c.fmt;
const Response = c.Response;
const Store = c.Store;
const eq = c.eq;
const starts = c.starts;
const join = c.join;
const decode = c.decode;
const param = c.param;
const xml = c.xml;
const failure = c.failure;
const has = c.has;
const json = c.json;
const next = c.next;
const removePrefix = c.removePrefix;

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
        try db.remove(try join(a, &.{ "tags", k }));
        try db.map.getPtr(k).?.setTag(tag);
        res = .{ .body = try fmt(a, "<CompleteMultipartUploadResult><ETag>{s}</ETag></CompleteMultipartUploadResult>", .{tag}) };
    } else if (m != .DELETE) return error.Invalid;
    try removePrefix(db, a, prefix);
    try db.remove(upload);
    return res;
}
pub fn handle(db: *Store, a: A, m: std.http.Method, path: S, q: S, body: S, mime: S, opts: ObjectOptions) !Response {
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
                try db.remove(t);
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
            try db.remove(try join(a, &.{ "btags", bucket }));
            try db.remove(b);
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
                try db.remove(tags);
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
            try db.remove(tags);
        },
        .GET, .HEAD => {},
        .DELETE => {
            try db.remove(tags);
            try db.remove(k);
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
pub const ObjectOptions = struct { range: S = "", copy: S = "", none: S = "" };
test "responses survive replacement and deletion, store owns request bytes" {
    var db = Store{};
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var original = "abc".*;
    _ = try handle(&db, a, .PUT, "test", "", "", "", .{});
    _ = try handle(&db, a, .PUT, "test/one", "", &original, "text/plain", .{});
    original[0] = 'x';
    const res = try handle(&db, a, .GET, "test/one", "", "", "", .{});
    _ = try handle(&db, a, .PUT, "test/one", "", "overwritten", "application/json", .{});
    _ = try handle(&db, a, .DELETE, "test/one", "", "", "", .{});
    try std.testing.expectEqualStrings("abc", res.body);
    try std.testing.expectEqualStrings("text/plain", res.mime);
    try std.testing.expectEqualStrings("\"900150983cd24fb0d6963f7d28e17f72\"", res.etag.?);
}
