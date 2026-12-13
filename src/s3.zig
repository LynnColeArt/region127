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
    if (m == .GET and ctx.has("location")) {
        const region = ctx.db.s3_region;
        if (eq(region, "us-east-1")) return .{ .body = "<LocationConstraint" ++ xml.ns ++ "/>" };
        return .{ .body = try c.fmt(a, "<LocationConstraint" ++ xml.ns ++ ">{s}</LocationConstraint>", .{region}) };
    }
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
            try response.add(a, "x-amz-bucket-region", ctx.db.s3_region);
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

fn message(ctx: Context, err: anyerror) !S {
    return switch (err) {
        error.NoSuchKey => "The specified key does not exist.",
        error.NoSuchBucket => "The specified bucket does not exist",
        error.NoSuchUpload => "The specified upload does not exist. The upload ID may be invalid, or the upload may have been aborted or completed.",
        error.NoSuchTagSet => "The TagSet does not exist",
        error.InvalidBucketName => "The specified bucket is not valid.",
        error.BucketAlreadyExists => "The requested bucket name is not available. The bucket namespace is shared by all users of the system. Please select a different name and try again.",
        error.BucketNotEmpty => "The bucket you tried to delete is not empty",
        error.InvalidPartOrder => "The list of parts was not in ascending order. Parts must be ordered by part number.",
        error.InvalidPart => "One or more of the specified parts could not be found. The part may not have been uploaded, or the specified entity tag may not match the part's entity tag.",
        error.InvalidPartNumber => "The requested partnumber is not satisfiable",
        error.InvalidRange, error.InvalidCopyRange => "The requested range is not satisfiable",
        error.InvalidCopySource => "Copy Source must mention the source bucket and key: sourcebucket/sourcekey",
        error.NoSuchCORSConfiguration => "The CORS configuration does not exist",
        error.NoSuchLifecycleConfiguration => "The lifecycle configuration does not exist",
        error.NoSuchWebsiteConfiguration => "The specified bucket does not have a website configuration",
        error.NoSuchBucketPolicy => "The bucket policy does not exist",
        error.ServerSideEncryptionConfigurationNotFoundError => "The server side encryption configuration was not found",
        error.BadDigest => "The Content-MD5 you specified did not match what we received.",
        error.PreconditionFailed => "At least one of the pre-conditions you specified did not hold",
        error.IncompleteBody => "The request body could not be read",
        error.MalformedXML => "The XML you provided was not well-formed or did not validate against our published schema",
        error.InvalidRequest => "This copy request is illegal because it is trying to copy an object to itself without changing the object's metadata, storage class, website redirect location or encryption attributes.",
        error.InvalidArgument => blk: {
            for ([_]S{ "max-keys", "max-parts", "max-uploads", "part-number-marker" }) |name| {
                if (ctx.has(name)) break :blk try c.fmt(ctx.a, "Argument {s} must be an integer between 0 and 2147483647", .{name});
            }
            if (ctx.r.header("x-amz-metadata-directive").len > 0) break :blk "Unknown metadata directive.";
            if (ctx.has("partNumber")) break :blk "Part number must be an integer between 1 and 10000, inclusive";
            if (ctx.has("uploadId")) break :blk "The upload ID and part number must be specified together.";
            break :blk "Invalid argument";
        },
        else => @errorName(err),
    };
}

pub fn failure(ctx: Context, err: anyerror) !c.Response {
    const r = ctx.r;
    const a = ctx.a;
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
    if (r.method == .HEAD) return .{ .status = status, .mime = "" };
    const code = switch (err) {
        error.InvalidHeader, error.InvalidCopySource => "InvalidArgument",
        error.InvalidCopyRange => "InvalidRange",
        else => @errorName(err),
    };
    return .{ .status = status, .body = try c.fmt(a, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Error><Code>{s}</Code><Message>{s}</Message><Resource>/{s}</Resource><RequestId>request-id</RequestId></Error>", .{ code, try message(ctx, err), try c.xml(a, r.path) }) };
}
pub fn handle(db: *c.Store, a: c.A, io: c.Io, r: c.Request) !c.Response {
    const ctx = try Context.init(db, a, io, r);
    var result = dispatch(ctx) catch |err| return failure(ctx, err);
    if (result.body.len == 0 and eq(result.mime, "application/xml") and result.status != .partial_content and r.method != .GET and !(r.method == .HEAD and ctx.key.len > 0)) result.mime = "";
    return result;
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
