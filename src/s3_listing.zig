// ListObjects v1/v2 and multipart upload listings share the same delimiter
// and pagination rules. Prefixes consume a result slot exactly once.
const std = @import("std");
const c = @import("core.zig");
const Context = @import("s3_request.zig");
const doc = @import("s3_xml.zig");
const dates = @import("dates.zig");
const A = c.A;
const S = c.S;
const eq = c.eq;
const Writer = std.Io.Writer;
const xml = c.xml;

pub fn buckets(db: *c.Store, a: A) !c.Response {
    var out: Writer.Allocating = .init(a);
    try out.writer.writeAll("<ListAllMyBucketsResult" ++ doc.ns ++ ">" ++ doc.owner ++ "<Buckets>");
    for (try db.keys(a, "bucket/")) |k| {
        const created = db.map.get(k).?.modified_ms;
        try out.writer.print("<Bucket><Name>{s}</Name><CreationDate>{s}</CreationDate></Bucket>", .{ try xml(a, k[7..]), try dates.format(a, created, .iso_millis) });
    }
    try out.writer.writeAll("</Buckets></ListAllMyBucketsResult>");
    return .{ .body = out.written() };
}

fn escape(a: A, bytes: S, url: bool) !S {
    if (!url) return xml(a, bytes);
    const hex = "0123456789ABCDEF";
    var buf: Writer.Allocating = .init(a);
    for (bytes) |b| {
        if (std.ascii.isAlphanumeric(b) or std.mem.findScalar(u8, "~-._", b) != null) {
            try buf.writer.writeByte(b);
        } else try buf.writer.writeAll(&.{ '%', hex[b >> 4], hex[b & 15] });
    }
    return buf.written();
}

const Row = struct {
    id: S,
    key: S,
    upload: S = "",
    common: bool = false,

    fn less(_: void, x: Row, y: Row) bool {
        if (eq(x.key, y.key)) return std.mem.lessThan(u8, x.upload, y.upload);
        return std.mem.lessThan(u8, x.key, y.key);
    }
};
const Mode = enum { v1, v2, uploads };

fn field(w: *Writer, a: A, comptime name: S, text: S, show_empty: bool) !void {
    if (text.len > 0 or show_empty) try w.print("<" ++ name ++ ">{s}</" ++ name ++ ">", .{try xml(a, text)});
}

pub fn list(ctx: Context) !c.Response {
    const a = ctx.a;
    const q = ctx.r.query;
    const mode: Mode = if (ctx.has("uploads")) .uploads else if (eq(try ctx.param("list-type"), "2")) .v2 else .v1;
    const prefix = try ctx.param("prefix");
    const delimiter = try ctx.param("delimiter");
    const limit = @min(try ctx.count(if (mode == .uploads) "max-uploads" else "max-keys", 1000), 1000);
    const token = try ctx.param("continuation-token");
    const marker = switch (mode) {
        .uploads => try ctx.param("key-marker"),
        .v1 => try ctx.param("marker"),
        .v2 => if (token.len > 0) token else try ctx.param("start-after"),
    };
    const id_marker = try ctx.param("upload-id-marker");
    const url = std.ascii.eqlIgnoreCase(try ctx.param("encoding-type"), "url");
    const want_owner = mode == .v1 or eq(try c.param(a, q, "fetch-owner"), "true");
    var rows: std.ArrayList(Row) = .empty;
    if (limit > 0) {
        const root = try c.join(a, &.{ if (mode == .uploads) "upload" else "s3", ctx.bucket, "" });
        const match = if (mode == .uploads) root else try std.mem.concat(a, u8, &.{ root, prefix });
        for (try ctx.db.keys(a, match)) |id| {
            const key = if (mode == .uploads) ctx.db.get(id).? else id[root.len..];
            if (!c.starts(key, prefix)) continue;
            try rows.append(a, .{ .key = key, .id = id, .upload = if (mode == .uploads) id[root.len..] else "" });
        }
        if (mode == .uploads) std.mem.sort(Row, rows.items, {}, Row.less);
    }
    var page: std.ArrayList(Row) = .empty;
    var truncated = false;
    var last_prefix: S = "";
    for (rows.items) |entry| {
        var row = entry;
        if (marker.len != 0) switch (std.mem.order(u8, row.key, marker)) {
            .lt => continue,
            .eq => if (mode != .uploads or id_marker.len == 0 or !std.mem.lessThan(u8, id_marker, row.upload)) continue,
            .gt => {},
        };
        if (delimiter.len != 0) {
            if (std.mem.find(u8, row.key[prefix.len..], delimiter)) |pos| {
                const common = row.key[0 .. prefix.len + pos + delimiter.len];
                if (eq(common, last_prefix) or !std.mem.lessThan(u8, marker, common)) continue;
                last_prefix = common;
                row = .{ .key = common, .id = "", .common = true };
            }
        }
        if (page.items.len == limit) {
            truncated = true;
            break;
        }
        try page.append(a, row);
    }

    var buf: Writer.Allocating = .init(a);
    const w = &buf.writer;
    const root: S = if (mode == .uploads) "ListMultipartUploadsResult" else "ListBucketResult";
    try w.print("<{s}" ++ doc.ns ++ ">", .{root});
    if (mode == .uploads) {
        try field(w, a, "Bucket", ctx.bucket, true);
        try field(w, a, "KeyMarker", marker, true);
        try field(w, a, "UploadIdMarker", id_marker, true);
        try w.print("<MaxUploads>{d}</MaxUploads>", .{limit});
    } else {
        try field(w, a, "Name", ctx.bucket, true);
        try w.print("<MaxKeys>{d}</MaxKeys>", .{limit});
        if (mode == .v1) try field(w, a, "Marker", marker, true) else {
            try w.print("<KeyCount>{d}</KeyCount>", .{page.items.len});
            if (token.len != 0) try field(w, a, "ContinuationToken", token, false) else try field(w, a, "StartAfter", marker, false);
        }
    }
    try field(w, a, "Prefix", prefix, true);
    try field(w, a, "Delimiter", delimiter, false);
    if (url) try w.writeAll("<EncodingType>url</EncodingType>");
    try w.print("<IsTruncated>{}</IsTruncated>", .{truncated});
    if (truncated) {
        const last = page.items[page.items.len - 1];
        switch (mode) {
            .uploads => {
                try field(w, a, "NextKeyMarker", last.key, true);
                try field(w, a, "NextUploadIdMarker", last.upload, true);
            },
            .v1 => try field(w, a, "NextMarker", last.key, true),
            .v2 => try field(w, a, "NextContinuationToken", last.key, true),
        }
    }
    for (page.items) |row| {
        if (row.common) continue;
        const entry = ctx.db.map.get(row.id).?;
        const meta = try Context.Metadata.load(ctx, row.id);
        const stamp = try dates.format(a, entry.modified_ms, .iso_millis);
        const name = try escape(a, row.key, url);
        if (mode == .uploads) {
            try w.print("<Upload><Key>{s}</Key><UploadId>{s}</UploadId>" ++ doc.initiator ++ doc.owner ++ "<StorageClass>{s}</StorageClass><Initiated>{s}</Initiated></Upload>", .{ name, row.upload, try xml(a, meta.storage), stamp });
        } else {
            try w.print("<Contents><Key>{s}</Key><LastModified>{s}</LastModified><ETag>{s}</ETag><Size>{d}</Size><StorageClass>{s}</StorageClass>{s}</Contents>", .{ name, stamp, entry.etag(), entry.data.len, try xml(a, meta.storage), if (want_owner) doc.owner else "" });
        }
    }
    for (page.items) |row| if (row.common) {
        try w.print("<CommonPrefixes><Prefix>{s}</Prefix></CommonPrefixes>", .{try escape(a, row.key, url)});
    };
    try w.print("</{s}>", .{root});
    return .{ .body = buf.written() };
}
