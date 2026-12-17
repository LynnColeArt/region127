const std = @import("std");
const c = @import("core.zig");
const xml = @import("s3_xml.zig");
const A = c.A;
const S = c.S;
const eq = c.eq;
const Context = @This();

db: *c.Store,
a: A,
r: c.Request,
bucket: S,
key: S,
id: S,
now: i64,
io: c.Io,

pub fn init(db: *c.Store, a: A, io: c.Io, r: c.Request) !Context {
    var components = std.mem.splitScalar(u8, r.path, '/');
    const bucket = components.first();
    const key = components.rest();
    if ((bucket.len == 0 and r.path.len != 0) or !xml.validText(r.path)) return error.InvalidArgument;
    return .{ .db = db, .a = a, .r = r, .bucket = bucket, .key = key, .id = try c.join(a, &.{ "s3", bucket, key }), .now = c.Io.Timestamp.now(io, .real).toMilliseconds(), .io = io };
}
pub fn param(self: Context, name: S) !S {
    const value = try c.param(self.a, self.r.query, name);
    if (!xml.validText(value)) return error.InvalidArgument;
    return value;
}
pub fn has(self: Context, name: S) bool {
    return c.has(self.r.query, name);
}
pub fn count(self: Context, name: S, default: usize) !usize {
    const bytes = try self.param(name);
    if (bytes.len == 0) return default;
    return decimal(bytes) orelse error.InvalidArgument;
}

// Match Go's signed 64-bit decimal input, including a leading plus sign.
// Zig's parseInt also accepts digit separators, which HTTP does not.
fn decimal(raw: S) ?usize {
    if (std.mem.findScalar(u8, raw, '_') != null) return null;
    const n = std.fmt.parseInt(i64, raw, 10) catch return null;
    return std.math.cast(usize, n);
}
pub fn store(self: Context, id: S, bytes: S, mime: S) !void {
    try self.db.put(id, bytes, mime);
    self.db.map.getPtr(id).?.modified_ms = self.now;
    if (self.db.s3_dir != null) try self.db.saveS3Index(self.a, id);
}
pub fn remove(self: Context, id: S) !void {
    try self.db.remove(id);
    try self.db.remove(try c.join(self.a, &.{ "meta", id }));
    try self.db.remove(try c.join(self.a, &.{ "tags", id }));
}
pub fn contentType(self: Context) S {
    const mime = self.r.header("content-type");
    return if (mime.len > 0) mime else "binary/octet-stream";
}
pub fn streaming(self: Context) bool {
    return c.starts(self.r.header("x-amz-content-sha256"), "STREAMING") or std.mem.find(u8, self.r.header("content-encoding"), "aws-chunked") != null;
}
pub fn data(self: Context) !S {
    if (!self.streaming()) return self.r.body;
    const bytes = try unchunk(self.a, self.r.body);
    const value = self.r.header("x-amz-decoded-content-length");
    if (value.len > 0) {
        const n = std.fmt.parseInt(usize, value, 10) catch return error.IncompleteBody;
        if (n != bytes.len) return error.IncompleteBody;
    }
    return bytes;
}
fn line(rest: *S) !S {
    const end = std.mem.find(u8, rest.*, "\r\n") orelse return error.IncompleteBody;
    const text = rest.*[0..end];
    rest.* = rest.*[end + 2 ..];
    return text;
}
fn unchunk(a: A, body: S) !S {
    var rest = body;
    var out: std.Io.Writer.Allocating = .init(a);
    while (true) {
        const header = try line(&rest);
        const hex = header[0 .. std.mem.findScalar(u8, header, ';') orelse header.len];
        for (hex) |b| if (!std.ascii.isHex(b)) return error.IncompleteBody;
        const n = std.fmt.parseInt(usize, hex, 16) catch return error.IncompleteBody;
        if (n == 0) {
            while (rest.len != 0) {
                const trailer = try line(&rest);
                if (trailer.len == 0) break;
                if (std.mem.findScalar(u8, trailer, ':') == null) return error.IncompleteBody;
            }
            if (rest.len != 0) return error.IncompleteBody;
            return out.written();
        }
        if (n > rest.len or !c.starts(rest[n..], "\r\n")) return error.IncompleteBody;
        try out.writer.writeAll(rest[0..n]);
        rest = rest[n + 2 ..];
    }
}

pub const Metadata = struct {
    headers: []const std.http.Header = &.{},
    storage: S = "STANDARD",
    parts: []const usize = &.{},

    pub fn load(ctx: Context, id: S) !Metadata {
        const raw = ctx.db.get(try c.join(ctx.a, &.{ "meta", id })) orelse return .{};
        // Returned strings can become response headers after the store unlocks.
        return std.json.parseFromSliceLeaky(Metadata, ctx.a, raw, .{ .allocate = .alloc_always });
    }
    pub fn save(self: Metadata, ctx: Context, id: S) !void {
        const key = try c.join(ctx.a, &.{ "meta", id });
        if (self.headers.len == 0 and self.parts.len == 0 and eq(self.storage, "STANDARD")) {
            if (ctx.db.get(key) != null) try ctx.db.remove(key);
        } else try ctx.db.save(key, try c.encode(ctx.a, self));
    }
    pub fn read(ctx: Context) !Metadata {
        var headers: std.ArrayList(std.http.Header) = .empty;
        for (ctx.r.headers.items) |h| {
            const name = try std.ascii.allocLowerString(ctx.a, h.name);
            if (!c.starts(name, "x-amz-meta-") and !eq(name, "x-amz-website-redirect-location") and !overridable(name)) continue;
            var value = h.value;
            if (eq(name, "content-encoding") and ctx.streaming()) {
                var tokens = std.mem.splitScalar(u8, value, ',');
                var kept: std.ArrayList(S) = .empty;
                while (tokens.next()) |raw| {
                    const t = std.mem.trim(u8, raw, " \t");
                    if (t.len > 0 and !eq(t, "aws-chunked")) try kept.append(ctx.a, t);
                }
                value = try std.mem.join(ctx.a, ",", kept.items);
            }
            if (value.len > 0) try headers.append(ctx.a, .{ .name = name, .value = value });
        }
        const storage = ctx.r.header("x-amz-storage-class");
        if (!xml.validText(storage)) return error.InvalidArgument;
        return .{ .headers = headers.items, .storage = if (storage.len > 0) storage else "STANDARD" };
    }
    pub const overrides = [_]S{ "content-language", "expires", "cache-control", "content-disposition", "content-encoding" };
    fn overridable(name: S) bool {
        for (overrides) |label| if (eq(name, label)) return true;
        return false;
    }
    pub fn apply(self: Metadata, ctx: Context, res: *c.Response) !void {
        if (!eq(self.storage, "STANDARD")) try res.add(ctx.a, "x-amz-storage-class", self.storage);
        for (self.headers) |h| {
            if (ctx.r.query.len != 0 and overridable(h.name) and
                (try ctx.param(try c.fmt(ctx.a, "response-{s}", .{h.name}))).len != 0) continue;
            try res.add(ctx.a, h.name, h.value);
        }
        if (ctx.r.query.len == 0) return;
        const mime = try ctx.param("response-content-type");
        if (mime.len != 0) {
            if (std.mem.findAny(u8, mime, "\r\n") != null) return error.InvalidArgument;
            res.mime = mime;
        }
        inline for (overrides) |name| {
            const value = try ctx.param("response-" ++ name);
            if (value.len > 0) try res.add(ctx.a, name, value);
        }
    }
};

pub const Source = struct { id: S, entry: c.Entry };
pub fn source(self: Context) !Source {
    var split = std.mem.splitScalar(u8, self.r.header("x-amz-copy-source"), '?');
    const decoded = try c.decode(self.a, split.first(), false);
    const path = if (c.starts(decoded, "/")) decoded[1..] else decoded;
    const slash = std.mem.findScalar(u8, path, '/') orelse return error.InvalidCopySource;
    if (slash == 0 or slash + 1 == path.len) return error.InvalidCopySource;
    if (self.db.get(try c.join(self.a, &.{ "bucket", path[0..slash] })) == null) return error.NoSuchBucket;
    const id = try c.join(self.a, &.{ "s3", path });
    return .{ .id = id, .entry = self.db.map.get(id) orelse return error.NoSuchKey };
}

pub const Span = struct { start: usize, end: usize };
pub fn range(spec: S, size: usize) !?Span {
    const raw = std.mem.trim(u8, spec, " \t");
    if (!c.starts(raw, "bytes=") or std.mem.findScalar(u8, raw, ',') != null) return null;
    var parts = std.mem.splitScalar(u8, raw[6..], '-');
    const first = std.mem.trim(u8, parts.first(), " \t");
    const last = std.mem.trim(u8, parts.next() orelse return null, " \t");
    if (parts.next() != null) return null;
    if (first.len == 0) {
        const n = decimal(last) orelse return null;
        if (n == 0 or size == 0) return error.InvalidRange;
        return .{ .start = size -| n, .end = size };
    }
    const start = decimal(first) orelse return null;
    const end = if (last.len == 0) size else blk: {
        const inclusive = decimal(last) orelse return null;
        if (inclusive < start) return null;
        break :blk @min(inclusive +| 1, size);
    };
    if (start >= size) return error.InvalidRange;
    return .{ .start = start, .end = end };
}

test "aws-chunked framing, trailers and truncation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("hello", try unchunk(a, "2;chunk-signature=abc\r\nhe\r\n3\r\nllo\r\n0\r\nx-amz-checksum-crc32: test\r\n\r\n"));
    for ([_]S{ "0\r\n\r\nextra", "f\r\nabc", "2\r\nxx\r\n", "ffffffffff\r\n", "0\r\nnot-a-trailer\r\n\r\n" }) |raw| try std.testing.expectError(error.IncompleteBody, unchunk(a, raw));
}
