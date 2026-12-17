const std = @import("std");
const c = @import("core.zig");
const tags = @import("s3_tags.zig");
const multipart = @import("s3_multipart.zig");
const Context = @import("s3_request.zig");
const Metadata = Context.Metadata;
const doc = @import("s3_xml.zig");
const dates = @import("dates.zig");
const S = c.S;
const eq = c.eq;

fn matches(raw: S, etag: S) bool {
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |value| {
        const tag = std.mem.trim(u8, value, " \"\t");
        if (eq(tag, "*") or eq(tag, std.mem.trim(u8, etag, "\""))) return true;
    }
    return false;
}

fn conditions(r: c.Request, entry: c.Entry) !bool {
    const etag = entry.etag();
    const modified = @divFloor(entry.modified_ms, 1000);
    const match = r.header("if-match");
    if (match.len > 0) {
        if (!matches(match, etag)) return error.PreconditionFailed;
    } else if (dates.httpSeconds(r.header("if-unmodified-since"))) |since| {
        if (modified > since) return error.PreconditionFailed;
    } else |_| {}
    const none = r.header("if-none-match");
    if (none.len > 0) return !matches(none, etag);
    const since = dates.httpSeconds(r.header("if-modified-since")) catch return true;
    return modified > since;
}

fn requestedSpan(ctx: Context, meta: Metadata, bytes: S, res: *c.Response) !?Context.Span {
    const a = ctx.a;
    return if (meta.parts.len > 0 and (try ctx.param("partNumber")).len != 0) blk: {
        const n = ctx.count("partNumber", 0) catch return error.InvalidPartNumber;
        if (n == 0 or n > meta.parts.len) return error.InvalidPartNumber;
        var pos: usize = 0;
        for (meta.parts[0 .. n - 1]) |size| pos = try std.math.add(usize, pos, size);
        const end = try std.math.add(usize, pos, meta.parts[n - 1]);
        if (end > bytes.len) return error.InvalidPartNumber;
        try res.add(a, "x-amz-mp-parts-count", try c.fmt(a, "{d}", .{meta.parts.len}));
        break :blk .{ .start = pos, .end = end };
    } else try Context.range(ctx.r.header("range"), bytes.len);
}
fn get(ctx: Context) !c.Response {
    const a = ctx.a;
    const e = ctx.db.map.get(ctx.id) orelse return error.NoSuchKey;
    var res = c.Response{ .etag = try a.dupe(u8, e.etag()), .mime = "" };
    try res.add(a, "last-modified", try dates.format(a, e.modified_ms, .http));
    if (!try conditions(ctx.r, e)) {
        res.status = .not_modified;
        return res;
    }
    const meta = try Metadata.load(ctx, ctx.id);
    res.mime = try a.dupe(u8, e.mime);
    try meta.apply(ctx, &res);
    try res.add(a, "accept-ranges", "bytes");
    const bytes = e.data;
    const span = requestedSpan(ctx, meta, bytes, &res) catch |err| {
        if (err != error.InvalidRange and err != error.InvalidPartNumber) return err;
        var failed = try @import("s3.zig").failure(ctx, err);
        failed.headers = res.headers;
        failed.etag = res.etag;
        return failed;
    };
    if (span) |s| {
        res.status = .partial_content;
        if (e.blob) |path| {
            res.file = .{ .file = try ctx.db.openBlob(path), .offset = s.start, .len = s.end - s.start };
        } else res.body = try a.dupe(u8, bytes[s.start..s.end]);
        res.range = if (s.start == s.end) try c.fmt(a, "bytes */{d}", .{bytes.len}) else try c.fmt(a, "bytes {d}-{d}/{d}", .{ s.start, s.end - 1, bytes.len });
    } else if (e.blob) |path| {
        res.file = .{ .file = try ctx.db.openBlob(path), .len = bytes.len };
    } else res.body = try a.dupe(u8, bytes);
    return res;
}
fn copy(ctx: Context) !c.Response {
    const a = ctx.a;
    const src = try ctx.source();
    const directive = ctx.r.header("x-amz-metadata-directive");
    const replace = std.ascii.eqlIgnoreCase(directive, "REPLACE");
    if (!replace and directive.len > 0 and !std.ascii.eqlIgnoreCase(directive, "COPY")) return error.InvalidArgument;
    if (!replace and eq(src.id, ctx.id)) return error.InvalidRequest;
    var meta = try Metadata.load(ctx, src.id);
    // CopyObject is one write, even when the source was uploaded in parts.
    meta.parts = &.{};
    if (replace) meta.headers = (try Metadata.read(ctx)).headers;
    const storage = ctx.r.header("x-amz-storage-class");
    if (!doc.validText(storage)) return error.InvalidArgument;
    if (storage.len > 0) meta.storage = storage;
    const tag = src.entry.etag();
    try ctx.store(ctx.id, src.entry.data, if (replace) ctx.contentType() else src.entry.mime);
    try ctx.db.map.getPtr(ctx.id).?.setTag(tag);
    try meta.save(ctx, ctx.id);
    const key = try c.join(a, &.{ "tags", ctx.id });
    if (ctx.r.header("x-amz-tagging").len != 0 and std.ascii.eqlIgnoreCase(ctx.r.header("x-amz-tagging-directive"), "REPLACE")) {
        try tags.header(ctx, ctx.id);
    } else if (ctx.db.get(try c.join(a, &.{ "tags", src.id }))) |raw| {
        try ctx.db.save(key, raw);
    } else try ctx.db.remove(key);
    return .{ .body = try c.fmt(a, "<CopyObjectResult><ETag>{s}</ETag><LastModified>{s}</LastModified></CopyObjectResult>", .{ tag, try dates.format(a, ctx.now, .iso_millis) }) };
}
fn put(ctx: Context) !c.Response {
    if (ctx.r.header("x-amz-copy-source").len > 0) return copy(ctx);
    const payload = try ctx.data();
    const digest = ctx.r.header("content-md5");
    if (digest.len > 0 and !ctx.streaming()) {
        var expected: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(payload, &expected, .{});
        const given = c.unbase64(ctx.a, digest) catch return error.BadDigest;
        if (!eq(&expected, given)) return error.BadDigest;
    }
    const meta = try Metadata.read(ctx);
    try ctx.store(ctx.id, payload, ctx.contentType());
    try meta.save(ctx, ctx.id);
    try tags.header(ctx, ctx.id);
    const entry = ctx.db.map.get(ctx.id).?;
    return .{ .etag = try ctx.a.dupe(u8, entry.etag()) };
}
pub fn handle(ctx: Context) !c.Response {
    const m = ctx.r.method;
    if (m != .HEAD and (ctx.has("uploadId") or (m == .POST and ctx.has("uploads")))) return multipart.handle(ctx);
    if ((m == .GET or m == .PUT) and ctx.has("acl")) {
        if (ctx.db.get(ctx.id) == null) return error.NoSuchKey;
        return .{ .body = if (m == .GET) doc.acl else "" };
    }
    if ((m == .GET or m == .PUT or m == .DELETE) and ctx.has("tagging")) {
        if (ctx.db.get(ctx.id) == null) return error.NoSuchKey;
        return tags.handle(ctx, ctx.id);
    }
    switch (m) {
        .GET, .HEAD => return get(ctx),
        .PUT => return put(ctx),
        .DELETE => {
            try ctx.remove(ctx.id);
            return .{ .status = .no_content };
        },
        else => return error.MethodNotAllowed,
    }
}
