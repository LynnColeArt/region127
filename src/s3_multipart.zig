const std = @import("std");
const c = @import("core.zig");
const Context = @import("s3_request.zig");
const xml = @import("s3_xml.zig");
const dates = @import("dates.zig");
const S = c.S;
const eq = c.eq;
const MD5 = std.crypto.hash.Md5;

fn initiate(ctx: Context) !c.Response {
    const id = try c.next(ctx.db, ctx.a);
    const upload = try c.join(ctx.a, &.{ "upload", ctx.bucket, id });
    try ctx.store(upload, ctx.key, ctx.contentType());
    try (try Context.Metadata.read(ctx)).save(ctx, upload);
    return .{ .body = try c.fmt(ctx.a, "<InitiateMultipartUploadResult" ++ xml.ns ++ "><Bucket>{s}</Bucket><Key>{s}</Key><UploadId>{s}</UploadId></InitiateMultipartUploadResult>", .{ ctx.bucket, try c.xml(ctx.a, ctx.key), id }) };
}
fn uploadPart(ctx: Context, prefix: S) !c.Response {
    const number = try ctx.count("partNumber", 0);
    if (number == 0 or number > 10000) return error.InvalidArgument;
    const part = try c.fmt(ctx.a, "{s}{d:0>5}", .{ prefix, number });
    const copy = ctx.r.header("x-amz-copy-source").len > 0;
    const data = if (copy) blk: {
        const source = try ctx.source();
        const bytes = source.entry.data;
        const spec = ctx.r.header("x-amz-copy-source-range");
        if (spec.len == 0) break :blk bytes;
        const span = (Context.range(spec, bytes.len) catch null) orelse return error.InvalidCopyRange;
        break :blk bytes[span.start..span.end];
    } else try ctx.data();
    try ctx.store(part, data, "");
    const entry = ctx.db.map.get(part).?;
    if (!copy) return .{ .etag = try ctx.a.dupe(u8, entry.etag()) };
    return .{ .body = try c.fmt(ctx.a, "<CopyPartResult><ETag>{s}</ETag><LastModified>{s}</LastModified></CopyPartResult>", .{ entry.etag(), try dates.format(ctx.a, ctx.now, .iso_millis) }) };
}
fn list(ctx: Context, id: S, upload: S, prefix: S) !c.Response {
    const a = ctx.a;
    const marker = try ctx.count("part-number-marker", 0);
    const max = try ctx.count("max-parts", 1000);
    const meta = try Context.Metadata.load(ctx, upload);
    var doc: std.Io.Writer.Allocating = .init(a);
    const out = &doc.writer;
    try out.print("<ListPartsResult" ++ xml.ns ++ "><Bucket>{s}</Bucket><Key>{s}</Key><UploadId>{s}</UploadId>" ++
        "<PartNumberMarker>{d}</PartNumberMarker><MaxParts>{d}</MaxParts>" ++ xml.initiator ++ xml.owner ++ "<StorageClass>{s}</StorageClass>", .{ ctx.bucket, try c.xml(a, ctx.key), id, marker, max, try c.xml(a, meta.storage) });
    var last: usize = 0;
    var truncated = false;
    var count: usize = 0;
    if (max > 0) for (try ctx.db.keys(a, prefix)) |part| {
        const number = try std.fmt.parseInt(usize, part[prefix.len..], 10);
        if (number <= marker) continue;
        if (count == max) {
            truncated = true;
            break;
        }
        const e = ctx.db.map.get(part).?;
        try out.print("<Part><PartNumber>{d}</PartNumber><LastModified>{s}</LastModified><ETag>{s}</ETag><Size>{d}</Size></Part>", .{ number, try dates.format(a, e.modified_ms, .iso_millis), e.etag(), e.size });
        last = number;
        count += 1;
    };
    if (truncated) try out.print("<NextPartNumberMarker>{d}</NextPartNumberMarker>", .{last});
    try out.print("<IsTruncated>{}</IsTruncated></ListPartsResult>", .{truncated});
    return .{ .body = doc.written() };
}
fn complete(ctx: Context, upload: S, prefix: S) !c.Response {
    const a = ctx.a;
    const doc = try xml.parse(a, try ctx.data(), "CompleteMultipartUpload");
    var data: std.Io.Writer.Allocating = .init(a);
    var sizes: std.ArrayList(usize) = .empty;
    var prev: usize = 0;
    var md5 = MD5.init(.{});
    for (doc.children.items) |piece| {
        if (!eq(piece.name, "Part")) continue;
        const num = std.fmt.parseInt(usize, std.mem.trim(u8, try piece.field("PartNumber"), " \t\r\n"), 10) catch return error.MalformedXML;
        if (num <= prev) return error.InvalidPartOrder;
        if (num > 10000) return error.InvalidPart;
        prev = num;
        const part = ctx.db.map.get(try c.fmt(a, "{s}{d:0>5}", .{ prefix, num })) orelse return error.InvalidPart;
        const tag = std.mem.trim(u8, try piece.field("ETag"), " \"\t\r\n");
        if (!eq(tag, std.mem.trim(u8, part.etag(), "\""))) return error.InvalidPart;
        if (data.written().len + part.data.len > ctx.db.max_multipart_bytes) return error.EntityTooLarge;
        try data.writer.writeAll(part.data);
        try sizes.append(a, part.data.len);
        var digest: [16]u8 = undefined;
        if ((try std.fmt.hexToBytes(&digest, tag)).len != digest.len) return error.InvalidPart;
        md5.update(&digest);
    }
    if (sizes.items.len == 0) return error.MalformedXML;
    var digest: [16]u8 = undefined;
    md5.final(&digest);
    const tag = try c.fmt(a, "\"{s}-{d}\"", .{ std.fmt.bytesToHex(digest, .lower), sizes.items.len });
    var meta = try Context.Metadata.load(ctx, upload);
    meta.parts = sizes.items;
    const info = ctx.db.map.get(upload) orelse return error.NoSuchUpload;
    try ctx.store(ctx.id, data.written(), info.mime);
    try ctx.db.map.getPtr(ctx.id).?.setTag(tag);
    // The persisted index holds the ETag. Re-record it after the multipart
    // tag replaces the plain body digest, or a restart would restore the
    // unsuffixed digest instead.
    if (ctx.db.s3_dir != null) try ctx.db.saveS3Index(ctx.a, ctx.id);
    try ctx.db.remove(try c.join(a, &.{ "tags", ctx.id }));
    try meta.save(ctx, ctx.id);
    const host = try c.xml(a, ctx.r.header("host"));
    const key = try c.xml(a, ctx.key);
    return .{ .body = try c.fmt(a, "<CompleteMultipartUploadResult><Location>http://{s}/{s}/{s}</Location><Bucket>{s}</Bucket><Key>{s}</Key><ETag>{s}</ETag></CompleteMultipartUploadResult>", .{ host, ctx.bucket, key, ctx.bucket, key, tag }) };
}
pub fn handle(ctx: Context) !c.Response {
    if (ctx.r.method == .POST and ctx.has("uploads")) return initiate(ctx);
    const id = try ctx.param("uploadId");
    if (id.len != 20 or std.mem.findScalar(u8, id, '/') != null) return error.NoSuchUpload;
    const upload = try c.join(ctx.a, &.{ "upload", ctx.bucket, id });
    const key = ctx.db.get(upload) orelse return error.NoSuchUpload;
    if (!eq(key, ctx.key)) return error.NoSuchUpload;
    const prefix = try c.join(ctx.a, &.{ "part", id, "" });
    const response: c.Response = switch (ctx.r.method) {
        .GET => return list(ctx, id, upload, prefix),
        .PUT => return uploadPart(ctx, prefix),
        .POST => try complete(ctx, upload, prefix),
        .DELETE => .{ .status = .no_content },
        else => return error.MethodNotAllowed,
    };
    try c.removePrefix(ctx.db, ctx.a, prefix);
    try ctx.remove(upload);
    return response;
}
