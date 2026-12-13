const std = @import("std");
const c = @import("core.zig");
const Context = @import("s3_request.zig");
const listing = @import("s3_listing.zig");
const objects = @import("s3_objects.zig");
const tags = @import("s3_tags.zig");
const xml = @import("s3_xml.zig");
const S = c.S;
const eq = c.eq;

fn validBucket(name: S) bool {
    if (name.len < 3 or name.len > 63 or !std.ascii.isAlphanumeric(name[0]) or !std.ascii.isAlphanumeric(name[name.len - 1])) return false;
    for (name) |b| if (!std.ascii.isLower(b) and !std.ascii.isDigit(b) and b != '-' and b != '.') return false;
    for ([_]S{ "..", ".-", "-." }) |bad| if (std.mem.find(u8, name, bad) != null) return false;
    var pieces = std.mem.splitScalar(u8, name, '.');
    var fields: usize = 0;
    while (pieces.next()) |part| {
        if (part.len > 3) return true;
        for (part) |b| if (!std.ascii.isDigit(b)) return true;
        fields += 1;
    }
    return fields != 4;
}

fn subresource(ctx: Context) bool {
    for ([_]S{ "acl", "cors", "website", "policy", "lifecycle", "logging", "replication", "requestPayment", "accelerate", "notification", "analytics", "inventory", "metrics", "ownershipControls", "publicAccessBlock", "intelligent-tiering", "object-lock", "encryption" }) |name| if (ctx.has(name)) return true;
    return false;
}
fn deleteObjects(ctx: Context) !c.Response {
    const req = try xml.parse(ctx.a, try ctx.data(), "Delete");
    const quiet = std.ascii.eqlIgnoreCase(req.field("Quiet") catch "", "true");
    var keys: std.ArrayList(S) = .empty;
    for (req.children.items) |node| {
        if (eq(node.name, "Object")) try keys.append(ctx.a, try node.field("Key"));
    }
    if (keys.items.len == 0 or keys.items.len > 1000) return error.MalformedXML;
    var doc: std.Io.Writer.Allocating = .init(ctx.a);
    try doc.writer.writeAll("<DeleteResult" ++ xml.ns ++ ">");
    for (keys.items) |key| {
        try ctx.remove(try c.join(ctx.a, &.{ "s3", ctx.bucket, key }));
        if (!quiet) try doc.writer.print("<Deleted><Key>{s}</Key></Deleted>", .{try c.xml(ctx.a, key)});
    }
    try doc.writer.writeAll("</DeleteResult>");
    return .{ .body = doc.written() };
}
fn versioning(ctx: Context) !c.Response {
    const key = try c.join(ctx.a, &.{ "versioning", ctx.bucket });
    if (ctx.r.method == .PUT) {
        const bytes = try ctx.data();
        const status = if (bytes.len == 0) "" else blk: {
            const doc = try xml.parse(ctx.a, bytes, "VersioningConfiguration");
            break :blk doc.field("Status") catch "";
        };
        try ctx.db.save(key, status);
        return .{};
    }
    const raw = ctx.db.get(key) orelse "";
    const field = if (raw.len > 0) try c.fmt(ctx.a, "<Status>{s}</Status>", .{try c.xml(ctx.a, raw)}) else "";
    return .{ .body = try c.fmt(ctx.a, "<VersioningConfiguration" ++ xml.ns ++ ">{s}</VersioningConfiguration>", .{field}) };
}
fn dispatch(ctx: Context) !c.Response {
    const a = ctx.a;
    const m = ctx.r.method;
    if (ctx.bucket.len == 0) {
        if (m == .GET) return listing.buckets(ctx.db, a);
        return error.InvalidBucketName;
    }
    const bucket = try c.join(a, &.{ "bucket", ctx.bucket });
    const exists = ctx.db.get(bucket) != null;
    if (ctx.key.len != 0) {
        if (!exists) return error.NoSuchBucket;
        return objects.handle(ctx);
    }
    if (m == .PUT and !subresource(ctx) and !ctx.has("versioning") and !ctx.has("tagging")) {
        if (!validBucket(ctx.bucket)) return error.InvalidBucketName;
        if (exists) return error.BucketAlreadyExists;
        try ctx.store(bucket, "", "");
        var response = c.Response{};
        try response.add(a, "location", try c.join(a, &.{ "", ctx.bucket }));
        return response;
    }
    if (!exists) return error.NoSuchBucket;
    if ((m == .PUT or m == .DELETE) and subresource(ctx)) return .{ .status = if (m == .DELETE) .no_content else .ok };
    if (m == .GET and ctx.has("uploads")) return listing.list(ctx);
    if (m == .GET and ctx.has("location")) return .{ .body = "<LocationConstraint" ++ xml.ns ++ "/>" };
    if ((m == .GET or m == .PUT) and ctx.has("versioning")) return versioning(ctx);
    if ((m == .GET or m == .PUT or m == .DELETE) and ctx.has("tagging")) return tags.handle(ctx, bucket);
    switch (m) {
        .GET => {
            if (ctx.has("acl")) return .{ .body = xml.acl };
            if (ctx.has("cors")) return error.NoSuchCORSConfiguration;
            if (ctx.has("lifecycle")) return error.NoSuchLifecycleConfiguration;
            if (ctx.has("website")) return error.NoSuchWebsiteConfiguration;
            if (ctx.has("policy")) return error.NoSuchBucketPolicy;
            if (ctx.has("encryption")) return error.ServerSideEncryptionConfigurationNotFoundError;
            return listing.list(ctx);
        },
        .HEAD => {
            var response = c.Response{};
            try response.add(a, "x-amz-bucket-region", "us-east-1");
            return response;
        },
        .POST => if (ctx.has("delete")) return deleteObjects(ctx) else return error.MethodNotAllowed,
        .DELETE => {
            const uploads = try c.join(a, &.{ "upload", ctx.bucket, "" });
            var it = ctx.db.map.keyIterator();
            while (it.next()) |id| if (c.starts(id.*, ctx.id) or c.starts(id.*, uploads)) return error.BucketNotEmpty;
            try ctx.remove(bucket);
            try ctx.db.remove(try c.join(a, &.{ "versioning", ctx.bucket }));
            return .{ .status = .no_content };
        },
        else => return error.MethodNotAllowed,
    }
}

pub fn handle(db: *c.Store, a: c.A, io: c.Io, r: c.Request) !c.Response {
    const ctx = try Context.init(db, a, io, r);
    return dispatch(ctx) catch |err| {
        const status: std.http.Status = switch (err) {
            error.StoreFull, error.OutOfMemory => return err,
            error.NoSuchBucket, error.NoSuchKey, error.NoSuchUpload, error.NoSuchTagSet, error.NoSuchCORSConfiguration, error.NoSuchLifecycleConfiguration, error.NoSuchWebsiteConfiguration, error.NoSuchBucketPolicy, error.ServerSideEncryptionConfigurationNotFoundError => .not_found,
            error.BucketNotEmpty, error.BucketAlreadyExists => .conflict,
            error.InvalidRange, error.InvalidPartNumber => .range_not_satisfiable,
            error.MethodNotAllowed => .method_not_allowed,
            error.PreconditionFailed => .precondition_failed,
            error.EntityTooLarge => .payload_too_large,
            else => .bad_request,
        };
        const code = if (err == error.InvalidHeader) "InvalidArgument" else @errorName(err);
        return .{ .status = status, .body = try c.fmt(a, "<Error><Code>{s}</Code><Message>{s}</Message><Resource>/{s}</Resource></Error>", .{ code, code, try c.xml(a, r.path) }) };
    };
}

test "responses survive replacement and deletion, store owns request bytes" {
    var db = c.Store{};
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var original = "abc".*;
    _ = try handle(&db, a, io, .{ .method = .PUT, .path = "test", .query = "" });
    var req = c.Request{ .method = .PUT, .path = "test/one", .query = "", .body = &original };
    try req.headers.append(a, .{ .name = "content-type", .value = "text/plain" });
    try req.headers.append(a, .{ .name = "x-amz-meta-test", .value = "example" });
    _ = try handle(&db, a, io, req);
    original[0] = 'x';
    const res = try handle(&db, a, io, .{ .method = .GET, .path = "test/one", .query = "" });
    _ = try handle(&db, a, io, .{ .method = .PUT, .path = "test/one", .query = "", .body = "overwritten" });
    _ = try handle(&db, a, io, .{ .method = .DELETE, .path = "test/one", .query = "" });
    try std.testing.expectEqualStrings("abc", res.body);
    try std.testing.expectEqualStrings("text/plain", res.mime);
    try std.testing.expectEqualStrings("example", res.headers.items[1].value);
    try std.testing.expectEqualStrings("\"900150983cd24fb0d6963f7d28e17f72\"", res.etag.?);
}
