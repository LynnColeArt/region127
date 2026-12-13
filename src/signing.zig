// AWS request signing for local fixtures. All returned buffers are owned by
// the caller's arena. No global credential or derived-key cache.
const std = @import("std");
const c = @import("core.zig");
const dates = @import("dates.zig");
const S = c.S;
const A = c.A;
const Request = c.Request;
const eq = c.eq;
const algorithm = "AWS4-HMAC-SHA256";
const unsigned = "UNSIGNED-PAYLOAD";
const hmac = std.crypto.auth.hmac;

pub const Credentials = struct { access_key: S, secret: S };
pub const Scope = struct { region: S = "us-east-1", service: S = "s3" };
pub const Scheme = enum { header_v4, presigned_v4, header_v2, presigned_v2 };

pub fn encodeComponent(a: A, bytes: S) !S {
    return uri(a, bytes, false);
}

fn uri(a: A, bytes: S, slash: bool) !S {
    var buf: std.Io.Writer.Allocating = .init(a);
    const hex = "0123456789ABCDEF";
    for (bytes) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~' or (slash and ch == '/')) {
            try buf.writer.writeByte(ch);
        } else try buf.writer.writeAll(&.{ '%', hex[ch >> 4], hex[ch & 15] });
    }
    return buf.written();
}

const Pair = struct {
    key: S,
    value: S,
    fn less(_: void, x: Pair, y: Pair) bool {
        return if (eq(x.key, y.key)) std.mem.lessThan(u8, x.value, y.value) else std.mem.lessThan(u8, x.key, y.key);
    }
};
fn queryString(a: A, raw: S, presign: bool, v2: bool) !S {
    var pairs: std.ArrayList(Pair) = .empty;
    var it = std.mem.tokenizeScalar(u8, raw, '&');
    while (it.next()) |pair| {
        var parts = std.mem.splitScalar(u8, pair, '=');
        const name = try c.decode(a, parts.first(), false);
        if (presign and eq(name, "X-Amz-Signature")) continue;
        if (v2 and !v2Subresource(name)) continue;
        const value = try c.decode(a, parts.rest(), false);
        try pairs.append(a, .{ .key = if (v2) name else try uri(a, name, false), .value = if (v2) value else try uri(a, value, false) });
    }
    std.mem.sort(Pair, pairs.items, {}, Pair.less);
    var buf: std.Io.Writer.Allocating = .init(a);
    for (pairs.items, 0..) |pair, i| {
        if (i > 0) try buf.writer.writeByte('&');
        try buf.writer.writeAll(pair.key);
        if (!v2 or pair.value.len > 0) try buf.writer.print("={s}", .{pair.value});
    }
    return buf.written();
}

fn names(a: A, r: Request, v2: bool) ![]const S {
    var seen = std.StringArrayHashMapUnmanaged(void).empty;
    if (!v2) try seen.put(a, "host", {});
    for (r.headers.items) |h| {
        const key = try std.ascii.allocLowerString(a, h.name);
        if (std.mem.trim(u8, h.value, " \t").len == 0) continue;
        if (c.starts(key, "x-amz-") or (!v2 and eq(key, "content-type"))) try seen.put(a, key, {});
    }
    const result = try a.dupe(S, seen.keys());
    std.mem.sort(S, result, {}, c.Store.less);
    return result;
}

fn headerLine(out: *std.Io.Writer, r: Request, name: S) !void {
    if (name.len == 0 or eq(name, "authorization")) return error.InvalidHeader;
    for (name) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '-' and ch != '_') return error.InvalidHeader;
    try out.print("{s}:", .{name});
    var found = false;
    for (r.headers.items) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.name, name)) continue;
        if (found) try out.writeByte(',');
        var tokens = std.mem.tokenizeAny(u8, entry.value, " \t");
        var first = true;
        while (tokens.next()) |word| {
            if (!first) try out.writeByte(' ');
            try out.writeAll(word);
            first = false;
        }
        found = true;
    }
    if (!found) return error.MissingSignedHeader;
    try out.writeByte('\n');
}

fn path(a: A, r: Request, s3: bool) !S {
    if (r.raw_path) |raw| return if (s3) raw else uri(a, raw, true);
    return c.fmt(a, "/{s}", .{try uri(a, r.path, true)});
}

pub fn canonical(a: A, r: Request, signed: S, payload: S, presign: bool, s3: bool) !S {
    const resource = try path(a, r, s3);
    const query = try queryString(a, r.query, presign, false);
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.print("{s}\n{s}\n{s}\n", .{ @tagName(r.method), resource, query });
    var it = std.mem.splitScalar(u8, signed, ';');
    var prior: S = "";
    var host = false;
    while (it.next()) |name| {
        if (!std.mem.lessThan(u8, prior, name)) return error.InvalidHeader;
        prior = name;
        if (eq(name, "host")) host = true;
        try headerLine(&out.writer, r, name);
    }
    if (!host or r.header("host").len == 0) return error.MissingSignedHeader;
    try out.writer.print("\n{s}\n{s}", .{ signed, payload });
    return out.written();
}

fn digest(bytes: S) [64]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return std.fmt.bytesToHex(out, .lower);
}
fn mac(key: S, bytes: S) [32]u8 {
    var out: [32]u8 = undefined;
    hmac.sha2.HmacSha256.create(&out, bytes, key);
    return out;
}
fn signature(a: A, key: S, scope: Scope, date: S, scope_text: S, request: S) ![64]u8 {
    const date_key = mac(try c.fmt(a, "AWS4{s}", .{key}), date[0..8]);
    const region_key = mac(&date_key, scope.region);
    const service_key = mac(&region_key, scope.service);
    const signing_key = mac(&service_key, "aws4_request");
    const input = try c.fmt(a, algorithm ++ "\n{s}\n{s}\n{s}", .{ date, scope_text, digest(request) });
    return std.fmt.bytesToHex(mac(&signing_key, input), .lower);
}

fn epoch(date: S) !i64 {
    if (date.len != 16 or date[8] != 'T' or date[15] != 'Z') return error.InvalidTime;
    var buf: [20]u8 = undefined;
    const iso = try std.fmt.bufPrint(&buf, "{s}-{s}-{s}T{s}:{s}:{s}Z", .{ date[0..4], date[4..6], date[6..8], date[9..11], date[11..13], date[13..15] });
    return @divExact(try dates.parseIso(iso), 1000);
}
fn set(a: A, r: *Request, name: S, value: S) !void {
    var i: usize = 0;
    while (i < r.headers.items.len) {
        if (std.ascii.eqlIgnoreCase(name, r.headers.items[i].name)) {
            _ = r.headers.orderedRemove(i);
        } else i += 1;
    }
    try r.headers.append(a, .{ .name = name, .value = value });
}
/// Set the date, payload digest and Authorization. Date is UTC in
/// YYYYMMDDTHHMMSSZ format. Request headers must use the supplied arena.
pub fn sign(a: A, r: *Request, creds: Credentials, scope: Scope, date: S) !void {
    _ = try epoch(date);
    const payload = if (eq(r.header("x-amz-content-sha256"), unsigned)) unsigned else try a.dupe(u8, &digest(r.body));
    try set(a, r, "x-amz-date", date);
    try set(a, r, "x-amz-content-sha256", payload);
    const signed = try std.mem.join(a, ";", try names(a, r.*, false));
    const request = try canonical(a, r.*, signed, payload, false, eq(scope.service, "s3"));
    const scope_text = try c.join(a, &.{ date[0..8], scope.region, scope.service, "aws4_request" });
    const sig = try signature(a, creds.secret, scope, date, scope_text, request);
    try set(a, r, "authorization", try c.fmt(a, algorithm ++ " Credential={s}/{s}, SignedHeaders={s}, Signature={s}", .{ creds.access_key, scope_text, signed, sig }));
}

const Auth = struct {
    credential: S = "",
    signed: S = "",
    signature: S = "",
    fn header(raw: S) !Auth {
        if (!c.starts(raw, algorithm ++ " ")) return error.InvalidAuthorization;
        var auth = Auth{};
        var it = std.mem.splitScalar(u8, raw[algorithm.len + 1 ..], ',');
        while (it.next()) |part| {
            var pair = std.mem.splitScalar(u8, std.mem.trim(u8, part, " \t"), '=');
            const key = pair.first();
            const slot = if (eq(key, "Credential")) &auth.credential else if (eq(key, "SignedHeaders")) &auth.signed else if (eq(key, "Signature")) &auth.signature else return error.InvalidAuthorization;
            if (slot.len != 0 or pair.rest().len == 0) return error.InvalidAuthorization;
            slot.* = pair.rest();
        }
        return auth;
    }
};

fn parameter(a: A, query: S, name: S) !S {
    var it = std.mem.splitScalar(u8, query, '&');
    var result: ?S = null;
    while (it.next()) |pair| {
        var parts = std.mem.splitScalar(u8, pair, '=');
        if (!eq(parts.first(), name)) continue;
        if (result != null) return error.InvalidAuthorization;
        result = try c.decode(a, parts.rest(), false);
    }
    return result orelse error.InvalidAuthorization;
}
fn seconds(raw: S) !i64 {
    for (raw) |b| if (!std.ascii.isDigit(b)) return error.InvalidTime;
    return std.fmt.parseInt(i64, raw, 10);
}

fn verifyV4(a: A, r: Request, creds: Credentials, now: i64, presign: bool) !Scheme {
    const date = if (presign) try parameter(a, r.query, "X-Amz-Date") else r.header("x-amz-date");
    const stamp = try epoch(date);
    const auth = if (presign) blk: {
        if (!eq(try parameter(a, r.query, "X-Amz-Algorithm"), algorithm)) return error.InvalidAuthorization;
        const expiry = try seconds(try parameter(a, r.query, "X-Amz-Expires"));
        if (expiry < 1 or expiry > 604800 or now > stamp + expiry or now < stamp - 900) return error.Expired;
        break :blk Auth{
            .credential = try parameter(a, r.query, "X-Amz-Credential"),
            .signed = try parameter(a, r.query, "X-Amz-SignedHeaders"),
            .signature = try parameter(a, r.query, "X-Amz-Signature"),
        };
    } else try Auth.header(r.header("authorization"));
    var parts = std.mem.splitScalar(u8, auth.credential, '/');
    if (!eq(parts.first(), creds.access_key)) return error.InvalidAccessKeyId;
    const scope_text = parts.rest();
    if (!eq(parts.next() orelse "", date[0..8])) return error.InvalidAuthorization;
    const scope = Scope{ .region = parts.next() orelse "", .service = parts.next() orelse "" };
    if (scope.region.len == 0 or scope.service.len == 0 or !eq(parts.rest(), "aws4_request")) return error.InvalidAuthorization;
    const declared = r.header("x-amz-content-sha256");
    const calculated = digest(r.body);
    const payload = if (declared.len > 0) declared else if (presign) unsigned else &calculated;
    if (!eq(payload, unsigned) and !eq(payload, &calculated)) return error.PayloadMismatch;
    const request = try canonical(a, r, auth.signed, payload, presign, eq(scope.service, "s3"));
    const wanted = try signature(a, creds.secret, scope, date, scope_text, request);
    if (auth.signature.len != 64 or !std.crypto.timing_safe.eql([64]u8, wanted, auth.signature[0..64].*)) return error.SignatureDoesNotMatch;
    return if (presign) .presigned_v4 else .header_v4;
}

fn v2Subresource(name: S) bool {
    for ([_]S{ "accelerate", "acl", "cors", "delete", "lifecycle", "location", "logging", "notification", "partNumber", "policy", "requestPayment", "tagging", "torrent", "uploadId", "uploads", "versionId", "versioning", "versions", "website", "response-cache-control", "response-content-disposition", "response-content-encoding", "response-content-language", "response-content-type", "response-expires" }) |key| {
        if (eq(key, name)) return true;
    }
    return false;
}

fn verifyV2(a: A, r: Request, creds: Credentials, now: i64, presign: bool) !Scheme {
    const header = r.header("authorization");
    var auth = std.mem.splitScalar(u8, if (c.starts(header, "AWS ")) header[4..] else "", ':');
    const user = if (presign) try parameter(a, r.query, "AWSAccessKeyId") else auth.first();
    if (!eq(user, creds.access_key)) return error.InvalidAccessKeyId;
    const supplied = if (presign) try parameter(a, r.query, "Signature") else auth.rest();
    const date = if (presign) try parameter(a, r.query, "Expires") else if (r.header("x-amz-date").len > 0) "" else r.header("date");
    if (presign and now > try seconds(date)) return error.Expired;
    var buf: std.Io.Writer.Allocating = .init(a);
    try buf.writer.print("{s}\n{s}\n{s}\n{s}\n", .{ @tagName(r.method), r.header("content-md5"), r.header("content-type"), date });
    for (try names(a, r, true)) |name| try headerLine(&buf.writer, r, name);
    try buf.writer.writeAll(try path(a, r, true));
    const query = try queryString(a, r.query, false, true);
    if (query.len > 0) try buf.writer.print("?{s}", .{query});
    var wanted: [20]u8 = undefined;
    hmac.HmacSha1.create(&wanted, buf.written(), creds.secret);
    const actual = try c.unbase64(a, supplied);
    if (actual.len != 20 or !std.crypto.timing_safe.eql([20]u8, wanted, actual[0..20].*)) return error.SignatureDoesNotMatch;
    return if (presign) .presigned_v2 else .header_v2;
}

/// Verify a fixture request using a caller-supplied clock (seconds since
/// epoch). The clock is used for presigned URL expiry, as in Flocigo.
pub fn verify(a: A, r: Request, creds: Credentials, now: i64) !Scheme {
    const auth = r.header("authorization");
    if (c.has(r.query, "X-Amz-Signature") or c.has(r.query, "X-Amz-Algorithm")) return verifyV4(a, r, creds, now, true);
    if (c.has(r.query, "Signature") or c.has(r.query, "AWSAccessKeyId")) return verifyV2(a, r, creds, now, true);
    if (c.starts(auth, algorithm ++ " ")) return verifyV4(a, r, creds, now, false);
    if (c.starts(auth, "AWS ")) return verifyV2(a, r, creds, now, false);
    return error.AccessDenied;
}

test "canonical request sorts repeated query values and normalizes headers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = Request{ .method = .GET, .path = "buck et/a~", .query = "b=2&a=zz&a=0&empty&pct=a%20b&plus=+" };
    try set(a, &r, "host", "localhost");
    try set(a, &r, "X-Amz-Meta-Example", "    one \t two  ");
    const got = try canonical(a, r, "host;x-amz-meta-example", "payload", false, true);
    try std.testing.expectEqualStrings("GET\n/buck%20et/a~\na=0&a=zz&b=2&empty=&pct=a%20b&plus=%2B\nhost:localhost\nx-amz-meta-example:one two\n\nhost;x-amz-meta-example\npayload", got);
}

test "v4 sign, verify and reject changed payload, URI or key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = Request{ .method = .PUT, .path = "bucket/key", .query = "", .body = "fixture" };
    const creds = Credentials{ .access_key = "alice", .secret = "example" };
    try set(a, &r, "host", "localhost");
    try set(a, &r, "Content-Type", "");
    try sign(a, &r, creds, .{}, "20260101T000000Z");
    try std.testing.expectEqual(Scheme.header_v4, try verify(a, r, creds, 0));
    try std.testing.expect(std.mem.find(u8, r.header("authorization"), "SignedHeaders=host;x-amz-content-sha256;x-amz-date,") != null);
    try std.testing.expectError(error.SignatureDoesNotMatch, verify(a, r, .{ .access_key = "alice", .secret = "wrong" }, 0));
    r.path = "changed";
    try std.testing.expectError(error.SignatureDoesNotMatch, verify(a, r, creds, 0));
    r.body = "changed";
    try std.testing.expectError(error.PayloadMismatch, verify(a, r, creds, 0));
    r.query = "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Date=19700101T000000Z&X-Amz-Expires=60";
    try std.testing.expectError(error.Expired, verify(a, r, creds, 61));
}
