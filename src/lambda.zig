const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const fmt = c.fmt;
const Response = c.Response;
const Store = c.Store;
const eq = c.eq;
const starts = c.starts;
const join = c.join;
const parse = c.parse;
const field = c.field;
const str = c.str;
const nameOf = c.nameOf;
const json = c.json;
const jerr = c.jerr;
const missing = c.missing;
const list = c.list;

pub fn handle(db: *Store, a: A, m: std.http.Method, path: S, body: S, invocation: S) !Response {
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
        try db.remove(codekey);
        try db.remove(k);
        return .{ .status = .no_content };
    }
    return error.Invalid;
}
