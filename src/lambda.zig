const std = @import("std");
const c = @import("core.zig");
const dates = @import("dates.zig");
const archive = @import("lambda_zip.zig");
const Job = @import("lambda_runner.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const Io = c.Io;
const Store = c.Store;
const Response = c.Response;
const Request = c.Request;
const eq = c.eq;

const base = "2015-03-31/functions";
const mime = "application/json";
const account = "000000000000";

// Zig serializes invalid UTF-8 byte slices as arrays. A bad URL marker
// must still produce a JSON string, as with Go's encoding/json.
fn messageText(a: A, value: S) !S {
    if (std.unicode.utf8ValidateSlice(value)) return value;
    var out: std.Io.Writer.Allocating = .init(a);
    var rest = value;
    while (rest.len != 0) {
        const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch 0;
        if (n != 0 and n <= rest.len and std.unicode.utf8ValidateSlice(rest[0..n])) {
            try out.writer.writeAll(rest[0..n]);
            rest = rest[n..];
        } else {
            try out.writer.writeAll(&std.unicode.replacement_character_utf8);
            rest = rest[1..];
        }
    }
    return out.written();
}

fn failure(a: A, status: std.http.Status, code: S, message: S) !Response {
    var res = Response{ .status = status, .mime = mime, .body = try c.encode(a, .{ .Type = "User", .__type = code, .message = try messageText(a, message) }) };
    try res.add(a, "x-amzn-errortype", code);
    return res;
}
fn invalid(a: A, message: S) !Response {
    return failure(a, .bad_request, "InvalidParameterValueException", message);
}
fn missing(a: A, name: S) !Response {
    return failure(a, .not_found, "ResourceNotFoundException", try c.fmt(a, "Function not found: arn:aws:lambda:us-east-1:" ++ account ++ ":function:{s}", .{name}));
}
fn method(a: A) !Response {
    return failure(a, .method_not_allowed, "MethodNotAllowedException", "method not allowed");
}
fn number(req: V, field: S, default: usize, min: usize, max: i64) !usize {
    if (req != .object) return error.Invalid;
    if (!req.object.contains(field)) return default;
    const n = try c.number(req, field, 0, max);
    if (n == 0) return default;
    if (n < min) return error.Invalid;
    return n;
}
fn stringMap(value: V) !void {
    if (value != .object) return error.Invalid;
    var it = value.object.iterator();
    while (it.next()) |kv| {
        if (kv.key_ptr.len == 0 or std.mem.findAny(u8, kv.key_ptr.*, "=\x00") != null or kv.value_ptr.* != .string or std.mem.findScalar(u8, kv.value_ptr.string, 0) != null) return error.Invalid;
    }
}
fn create(db: *Store, a: A, io: Io, r: Request) !Response {
    const req = c.parse(a, r.body) catch |err| return failure(a, .bad_request, "ValidationException", if (err == error.UnexpectedEndOfInput) "invalid JSON request body: unexpected EOF" else "Invalid JSON request body");
    const name = c.str(req, "FunctionName") catch return invalid(a, "FunctionName is required");
    if (name.len > 64) return invalid(a, "FunctionName must match [a-zA-Z0-9-_]+ and be at most 64 characters");
    for (name) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return invalid(a, "FunctionName must match [a-zA-Z0-9-_]+ and be at most 64 characters");
    const runtime = c.str(req, "Runtime") catch return invalid(a, "Runtime is required");
    const code = c.get(req, "Code");
    if (code != .object) return invalid(a, "Code is required");
    for ([_]S{ "S3Bucket", "S3Key", "S3ObjectVersion" }) |k| if (c.text(code, k).len > 0) return invalid(a, "S3-hosted code is not supported by floci-go; provide Code.ZipFile (base64) instead");
    const b64 = c.str(code, "ZipFile") catch return invalid(a, "Code.ZipFile is required");
    const raw = c.unbase64(a, b64) catch return invalid(a, "Invalid base64 package");
    {
        const pause = try db.pause(io);
        defer pause.relock();
        _ = archive.unpack(a, io, raw, null) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return invalid(a, "Code.ZipFile is not a valid ZIP archive: zip: not a valid zip file"),
        };
    }
    const timeout = number(req, "Timeout", 3, 1, 900) catch return invalid(a, "Timeout must be between 1 and 900 seconds");
    const memory = number(req, "MemorySize", 128, 128, 10240) catch return invalid(a, "MemorySize must be between 128 and 10240 MB");
    const env = c.get(req, "Environment");
    if (env != .null) {
        if (env != .object) return error.Invalid;
        if (env.object.get("Variables")) |vars| try stringMap(vars);
    }
    const tags = c.get(req, "Tags");
    if (tags != .null) try stringMap(tags);
    const k = try c.join(a, &.{ "fn", try std.ascii.allocLowerString(a, name) });
    const arn = try c.fmt(a, "arn:aws:lambda:us-east-1:" ++ account ++ ":function:{s}", .{name});
    if (db.get(k) != null) return failure(a, .conflict, "ConflictException", try c.fmt(a, "Function already exist: {s}", .{arn}));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    const now = Io.Timestamp.now(io, .real).toMilliseconds();
    const description: ?S = c.str(req, "Description") catch null;
    var response = try c.toJson(a, .{
        .FunctionName = name,
        .FunctionArn = arn,
        .Runtime = runtime,
        .Handler = c.str(req, "Handler") catch "floci/handler",
        .Role = c.str(req, "Role") catch "arn:aws:iam::" ++ account ++ ":role/floci-lambda-role",
        .Description = description,
        .Timeout = timeout,
        .MemorySize = memory,
        .CodeSize = raw.len,
        .CodeSha256 = try c.base64(a, &digest),
        .PackageType = "Zip",
        .Version = "$LATEST",
        .State = "Active",
        .LastUpdateStatus = "Successful",
        .LastModified = try dates.format(a, now - @mod(now, 1000), .iso),
        .Architectures = [_]S{"x86_64"},
        .Environment = if (env == .null) @as(?V, null) else env,
    });
    response.mime = mime;
    response.status = .created;
    try response.add(a, "location", try c.join(a, &.{ "", base, name }));
    try db.saveDocument(k, response.body);
    try db.save(try c.join(a, &.{ "code", k }), raw);
    if (tags == .object and tags.object.count() > 0) try db.save(try c.join(a, &.{ "labels", k }), try c.encode(a, tags));
    return response;
}
fn list(db: *Store, a: A, q: S) !Response {
    const max = try c.param(a, q, "MaxItems");
    const count = if (max.len == 0) 0 else std.fmt.parseInt(i64, max, 10) catch return invalid(a, "MaxItems must be an integer");
    if (count < 0 or count > 10000) return invalid(a, "MaxItems must be between 1 and 10000");
    const limit: usize = if (count == 0) 50 else @intCast(count);
    const marker = try c.param(a, q, "Marker");
    const keys = try db.keys(a, "fn/");
    var start: usize = 0;
    if (marker.len != 0) {
        for (keys, 0..) |k, i| {
            if (std.ascii.eqlIgnoreCase(k[3..], marker)) {
                start = i + 1;
                break;
            }
        } else return invalid(a, try c.fmt(a, "Invalid Marker: {s}", .{marker}));
    }
    const end = @min(keys.len, start + limit);
    const rows = try a.alloc(V, end - start);
    for (keys[start..end], rows) |k, *v| v.* = try c.parse(a, db.get(k).?);
    const next: ?S = if (end < keys.len) try c.str(rows[rows.len - 1], "FunctionName") else null;
    var response = try c.toJson(a, .{ .Functions = rows, .NextMarker = next });
    response.mime = mime;
    return response;
}

fn invoke(db: *Store, a: A, io: Io, r: Request, k: S, name: S) !Response {
    if (r.body.len > 6 * 1024 * 1024) return failure(a, .payload_too_large, "PayloadTooLargeException", "payload must be smaller than 6MB");
    const mode = r.header("x-amz-invocation-type");
    const event = eq(mode, "Event");
    const dry = eq(mode, "DryRun");
    if (mode.len > 0 and !event and !dry and !eq(mode, "RequestResponse")) return invalid(a, try c.fmt(a, "Unknown invocation type {s}", .{try c.encode(a, mode)}));
    const raw = db.get(k) orelse return missing(a, name);
    const config = try c.parse(a, raw);
    var res = Response{ .mime = "" };
    const id = try c.uuid(a, io);
    try res.add(a, "x-amzn-requestid", id);
    if (dry) {
        res.status = .no_content;
        return res;
    }
    var result = Job.Result{ .body = r.body };
    const runtime = try c.str(config, "Runtime");
    const callback = db.runners.get(runtime);
    if (callback != null or std.ascii.startsWithIgnoreCase(runtime, "provided")) {
        const root = if (callback != null) "" else db.runtime_dir orelse return failure(a, .forbidden, "AccessDeniedException", "Trusted local runtimes require -allow-local-runtimes");
        if (db.active_runtimes.fetchAdd(1, .monotonic) >= 8) {
            _ = db.active_runtimes.fetchSub(1, .monotonic);
            return failure(a, .too_many_requests, "TooManyRequestsException", "Too many active local runtimes");
        }
        var submitted = false;
        defer if (!submitted) {
            _ = db.active_runtimes.fetchSub(1, .monotonic);
        };
        const client = r.header("x-amz-client-context");
        const input = Job{ .callback = callback, .root = root, .config = raw, .code = db.get(try c.join(a, &.{ "code", k })) orelse return missing(a, name), .event = r.body, .request_id = id, .client_context = c.unbase64(a, client) catch client };
        if (event) {
            var arena = std.heap.ArenaAllocator.init(c.heap);
            errdefer arena.deinit();
            const job = try input.clone(arena.allocator());
            try db.runtime_jobs.concurrent(io, Job.runAsync, .{ job, io, db, arena });
            submitted = true;
        } else {
            // Never hold the global lock across execution or use a borrowed
            // code/config slice after a concurrent DeleteFunction.
            const job = try input.clone(a);
            const pause = try db.pause(io);
            defer pause.relock();
            result = job.execute(a, io) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => return err,
                else => .{ .failure = "InternalError", .body = try c.encode(a, .{ .errorType = "InternalError", .errorMessage = @errorName(err) }) },
            };
        }
    }
    if (event) {
        res.status = .accepted;
        return res;
    }
    res.mime = mime;
    res.body = result.body;
    try res.add(a, "x-amz-executed-version", "$LATEST");
    if (result.failure) |code| try res.add(a, "x-amz-function-error", code);
    if (eq(r.header("x-amz-log-type"), "Tail")) try res.add(a, "x-amz-log-result", try c.base64(a, Job.tail(result.logs)));
    return res;
}
pub fn handle(db: *Store, a: A, io: Io, r: Request) !Response {
    const path = std.mem.trimEnd(u8, r.path, "/");
    if (eq(path, base)) return switch (r.method) {
        .POST => create(db, a, io, r),
        .GET => list(db, a, r.query),
        else => method(a),
    };
    if (!c.starts(path, base ++ "/")) return missing(a, path);
    var parts = std.mem.splitScalar(u8, path[base.len + 1 ..], '/');
    const name = parts.first();
    const sub = parts.rest();
    const k = try c.join(a, &.{ "fn", try std.ascii.allocLowerString(a, name) });
    if (eq(sub, "invocations")) {
        if (r.method != .POST) return failure(a, .method_not_allowed, "MethodNotAllowedException", "invocations accepts POST only");
        return invoke(db, a, io, r, k, name);
    }
    const code_key = try c.join(a, &.{ "code", k });
    if (eq(sub, "code")) {
        if (r.method != .GET) return method(a);
        const bytes = db.get(code_key) orelse return missing(a, name);
        var response = Response{ .mime = "application/zip", .body = try a.dupe(u8, bytes) };
        try response.add(a, "content-disposition", try c.fmt(a, "attachment; filename=\"{s}.zip\"", .{name}));
        return response;
    }
    if (sub.len > 0) return failure(a, .not_found, "ResourceNotFoundException", try c.fmt(a, "unknown API route /{s}", .{path}));
    if (r.method != .DELETE and r.method != .GET) return method(a);
    const raw = db.get(k) orelse return missing(a, name);
    const labels = try c.join(a, &.{ "labels", k });
    if (r.method == .DELETE) {
        try db.remove(code_key);
        try db.remove(labels);
        try db.remove(k);
        return .{ .status = .no_content, .mime = "" };
    }
    const config = try c.parse(a, raw);
    const host = try r.authority(a, db.port);
    const location = try c.fmt(a, "http://{s}/" ++ base ++ "/{s}/code", .{ host, try c.str(config, "FunctionName") });
    const tags: ?V = if (db.get(labels)) |bytes| try c.parse(a, bytes) else null;
    var response = try c.toJson(a, .{ .Configuration = config, .Code = .{ .Location = location, .RepositoryType = "floci" }, .Tags = tags });
    response.mime = mime;
    return response;
}

test {
    _ = archive;
}
