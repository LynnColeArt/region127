//! S3 Vectors. Vectors are rounded to float32 on ingestion and compared
//! using float64 accumulators. Search retains at most topK scores and keys.
const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const Response = c.Response;
const Store = c.Store;
const eq = c.eq;
const fmt = c.fmt;
const text = c.text;
const get = c.get;
const json = c.json;
const arn = "arn:aws:s3vectors:us-east-1:123456789012:bucket/";
const Operation = enum {
    CreateVectorBucket,
    GetVectorBucket,
    DeleteVectorBucket,
    ListVectorBuckets,
    CreateVectorIndex,
    GetVectorIndex,
    DeleteVectorIndex,
    ListVectorIndexes,
    PutVectors,
    GetVectors,
    DeleteVectors,
    ListVectors,
    SearchVectors,
    fn of(name: S) ?Operation {
        inline for (std.meta.fields(Operation)) |field| {
            if (std.ascii.eqlIgnoreCase(name, field.name)) return @enumFromInt(field.value);
        }
        if (std.ascii.eqlIgnoreCase(name, "QueryVectors")) return .SearchVectors;
        if (eq(name, "CreateIndex")) return .CreateVectorIndex;
        if (eq(name, "GetIndex")) return .GetVectorIndex;
        if (eq(name, "DeleteIndex")) return .DeleteVectorIndex;
        if (eq(name, "ListIndexes")) return .ListVectorIndexes;
        return null;
    }
};
fn fault(a: A, status: std.http.Status, code: S, message: S) !Response {
    var res = try c.fault(a, code, message);
    res.status = status;
    try res.add(a, "x-amzn-ErrorType", code);
    return res;
}
pub fn invalid(a: A, message: S) !Response {
    return fault(a, .bad_request, "ValidationException", message);
}
fn missing(a: A, kind: S, name: S) !Response {
    return fault(a, .not_found, "ResourceNotFoundException", try fmt(a, "The specified vector {s} does not exist: {s}", .{ kind, name }));
}
fn conflict(a: A, message: S) !Response {
    return fault(a, .conflict, "ConflictException", message);
}
fn validName(name: S) bool {
    if (name.len < 3 or name.len > 63 or !std.ascii.isAlphanumeric(name[0]) or !std.ascii.isAlphanumeric(name[name.len - 1])) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return false;
    return true;
}
fn option(v: V, name: S, default: bool) !bool {
    return switch (get(v, name)) {
        .null => default,
        .bool => |b| b,
        else => error.Invalid,
    };
}
fn floats(v: V) ![]const V {
    return if (v == .array) v.array.items else c.array(v, "float32");
}
fn components(a: A, v: V, dim: usize) ![]f32 {
    const values = try floats(v);
    if (values.len != dim) return error.Invalid;
    const result = try a.alloc(f32, dim);
    for (values, result) |x, *out| {
        const n = try c.asFloat(x);
        if (@abs(n) > std.math.floatMax(f32)) return error.Invalid;
        out.* = @floatCast(n);
    }
    return result;
}
fn distance(query: []const f32, stored: []const f32, cosine: bool) f64 {
    var dot: f64 = 0;
    var x2: f64 = 0;
    var y2: f64 = 0;
    var diff: f64 = 0;
    for (query, stored) |left, right| {
        const x: f64 = left;
        const y: f64 = right;
        dot += x * y;
        x2 += x * x;
        y2 += y * y;
        diff += (x - y) * (x - y);
    }
    if (!cosine) return @sqrt(diff);
    if (x2 == 0 or y2 == 0) return 1;
    return 1 - std.math.clamp(dot / (@sqrt(x2) * @sqrt(y2)), -1, 1);
}
fn compare(x: V, y: V) ?std.math.Order {
    if (x == .string and y == .string) return std.mem.order(u8, x.string, y.string);
    if (x == .bool and y == .bool) return std.math.order(@intFromBool(x.bool), @intFromBool(y.bool));
    return std.math.order(c.asFloat(x) catch return null, c.asFloat(y) catch return null);
}
fn inRange(value: V, bounds: V) bool {
    if (bounds != .object or value == .bool) return false;
    var ops = bounds.object.iterator();
    while (ops.next()) |e| {
        const op = e.key_ptr.*;
        const order = compare(value, e.value_ptr.*) orelse return false;
        if (eq(op, "gt")) {
            if (order != .gt) return false;
        } else if (eq(op, "gte")) {
            if (order == .lt) return false;
        } else if (eq(op, "lt")) {
            if (order != .lt) return false;
        } else if (eq(op, "lte")) {
            if (order == .gt) return false;
        } else return false;
    }
    return true;
}
fn matchesBool(spec: V, meta: V) bool {
    for ([_]S{ "must", "filter", "should", "must_not" }) |op| {
        const node = get(spec, op);
        if (node == .null) continue;
        const single = [_]V{node};
        const clauses: []const V = if (node == .array) node.array.items else &single;
        var matched: usize = 0;
        for (clauses) |clause| if (matches(clause, meta)) {
            matched += 1;
        };
        if (eq(op, "should")) {
            if (clauses.len > 0 and matched == 0) return false;
        } else if (eq(op, "must_not")) {
            if (matched != 0) return false;
        } else if (matched != clauses.len) return false;
    }
    return true;
}
fn matches(node: V, meta: V) bool {
    if (node != .object) return true;
    var it = node.object.iterator();
    while (it.next()) |entry| {
        const op = entry.key_ptr.*;
        const spec = entry.value_ptr.*;
        if (eq(op, "match_all")) continue;
        if (eq(op, "bool")) {
            if (!matchesBool(spec, meta)) return false;
        } else if (eq(op, "exists")) {
            if (meta != .object or !meta.object.contains(text(spec, "field"))) return false;
        } else if (eq(op, "term") or eq(op, "terms") or eq(op, "match") or eq(op, "prefix") or eq(op, "range")) {
            if (spec != .object) return false;
            var fields = spec.object.iterator();
            while (fields.next()) |e| {
                const val = c.field(meta, e.key_ptr.*) catch return false;
                const want = e.value_ptr.*;
                if (eq(op, "range")) {
                    if (!inRange(val, want)) return false;
                } else if (eq(op, "prefix")) {
                    if (val != .string or want != .string or !c.starts(val.string, want.string)) return false;
                } else if (eq(op, "terms") and want == .array) {
                    for (want.array.items) |candidate| {
                        if (compare(val, candidate) == .eq) break;
                    } else return false;
                } else if (compare(val, want) != .eq) return false;
            }
        } else if (compare(get(meta, op), spec) != .eq) return false;
    }
    return true;
}
const Projection = struct {
    data: bool,
    metadata: bool,
    fn of(v: V, op: Operation) !Projection {
        return .{ .data = op != .SearchVectors and try option(v, "returnData", false), .metadata = try option(v, "returnMetadata", op != .ListVectors) };
    }
    fn read(self: Projection, a: A, entry: c.Entry) !V {
        var obj = try c.parse(a, entry.data);
        if (self.data) try obj.object.put(a, "data", try c.from(a, .{ .float32 = entry.coordinates }));
        if (!self.metadata) _ = obj.object.swapRemove("metadata");
        return obj;
    }
};
const Match = struct {
    key: S,
    score: f64,
    fn worstFirst(_: void, x: Match, y: Match) std.math.Order {
        return if (x.score == y.score) std.mem.order(u8, y.key, x.key) else std.math.order(y.score, x.score);
    }
};
fn search(db: *Store, a: A, prefix: S, dim: usize, config: V, v: V, sdk: bool) !Response {
    const size = (try floats(get(v, "queryVector"))).len;
    if (size != dim) return invalid(a, try fmt(a, "The query vector dimension {d} does not match the index dimension {d}.", .{ size, dim }));
    const query = try components(a, get(v, "queryVector"), dim);
    const top = try c.optionalNumber(v, "topK", 10, std.math.maxInt(i64));
    const cosine = eq(text(config, "distanceMetric"), "cosine");
    const filter = get(v, "filter");
    var ranked: std.PriorityQueue(Match, void, Match.worstFirst) = .empty;
    var scratch = std.heap.ArenaAllocator.init(c.heap);
    defer scratch.deinit();
    const alloc = scratch.allocator();
    var it = db.map.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        if (!c.starts(key, prefix)) continue;
        if (filter == .object and filter.object.count() != 0) {
            defer _ = scratch.reset(.{ .retain_with_limit = 131072 });
            const item = try c.parse(alloc, e.value_ptr.data);
            if (!matches(filter, get(item, "metadata"))) continue;
        }
        const data = e.value_ptr.coordinates;
        if (data.len != dim) return error.Invalid;
        const hit = Match{ .key = key, .score = distance(query, data, cosine) };
        if (ranked.count() == top) {
            if (Match.worstFirst({}, hit, ranked.peek().?) != .gt) continue;
            _ = ranked.pop();
        }
        try ranked.push(a, hit);
    }
    const len = ranked.count();
    const projection = try Projection.of(v, .SearchVectors);
    const items = try a.alloc(V, len);
    const scores = try a.alloc(f64, len);
    // Pop the worst match first and fill the output from the back.
    var remaining = len;
    while (ranked.pop()) |hit| {
        remaining -= 1;
        scores[remaining] = hit.score;
        const item = &items[remaining];
        item.* = try projection.read(a, db.map.get(hit.key).?);
        if (sdk and c.boolean(v, "returnDistance")) try item.object.put(a, "distance", .{ .float = hit.score });
    }
    return c.toJson(a, .{ .vectors = items, .distances = if (try option(v, "returnDistance", true)) scores else null });
}
fn segment(key: S, count: usize) usize {
    var h: u32 = 2166136261;
    for (key) |ch| h = (h ^ ch) *% 16777619;
    return h % count;
}
fn list(db: *Store, a: A, op: Operation, prefix: S, v: V) !Response {
    const limit = c.number(v, "maxResults", 1, std.math.maxInt(i64)) catch std.math.maxInt(usize);
    const raw = text(v, "nextToken");
    const decoded = c.decodeToken(a, raw) catch "";
    const after = if (c.starts(decoded, "v1:")) decoded[3..] else raw;
    const filter = if (op == .ListVectorBuckets) text(v, "prefix") else "";
    const count = if (op == .ListVectors and get(v, "segmentCount") != .null)
        c.number(v, "segmentCount", 1, 32) catch return invalid(a, "segmentCount must be between 1 and 32.")
    else
        0;
    const idx = if (count != 0) c.number(v, "segmentIndex", 0, @intCast(count - 1)) catch return invalid(a, "segmentIndex must be between 0 and segmentCount - 1.") else 0;
    const projection = try Projection.of(v, op);
    var result: std.ArrayList(V) = .empty;
    var token: ?S = null;
    var last: S = "";
    for (try db.keys(a, prefix)) |k| {
        const name = k[prefix.len..];
        if (!c.starts(name, filter) or std.mem.order(u8, name, after) != .gt) continue;
        if (count > 0 and segment(name, count) != idx) continue;
        if (result.items.len == limit) {
            // Resume after the last emitted key so page boundaries never lose an item.
            const cursor = try fmt(a, "v1:{s}", .{last});
            const enc = std.base64.url_safe.Encoder;
            token = enc.encode(try a.alloc(u8, enc.calcSize(cursor.len)), cursor);
            break;
        }
        last = name;
        const entry = db.map.get(k).?;
        var item = if (op == .ListVectors) try projection.read(a, entry) else try c.parse(a, entry.data);
        if (op == .ListVectorBuckets) {
            _ = item.object.swapRemove("encryptionConfiguration");
            try item.object.put(a, "region", c.string("us-east-1"));
        }
        try result.append(a, item);
    }
    return switch (op) {
        .ListVectorBuckets => c.toJson(a, .{ .vectorBuckets = result.items, .nextToken = token }),
        .ListVectorIndexes => c.toJson(a, .{ .vectorIndexes = result.items, .nextToken = token }),
        .ListVectors => c.toJson(a, .{ .vectors = result.items, .nextToken = token }),
        else => unreachable,
    };
}
fn invalidName(a: A, kind: S, name: S) !Response {
    if (name.len == 0) return invalid(a, try fmt(a, "vector {s} name must not be empty.", .{kind}));
    return invalid(a, try fmt(a, "The vector {s} name {s} is not valid. Names must be 3 to 63 characters of letters, digits, dots, underscores or hyphens.", .{ kind, try c.encode(a, name) }));
}

fn createIndex(db: *Store, a: A, bucket: S, b: S, v: V, now: i64) !Response {
    const n = text(v, "indexName");
    if (!validName(n)) return invalidName(a, "index", n);
    const data_type = c.str(v, "dataType") catch "float32";
    if (!eq(data_type, "float32")) return invalid(a, try fmt(a, "The data type {s} is not supported; only float32 is supported.", .{try c.encode(a, data_type)}));
    const dim = c.number(v, "dimension", 1, 4096) catch {
        const given = get(v, "dimension");
        return invalid(a, try fmt(a, "The dimension {s} is not valid. The dimension must be between 1 and 4096.", .{if (given == .null) "0" else try c.encode(a, given)}));
    };
    const metric = c.str(v, "distanceMetric") catch "cosine";
    if (!eq(metric, "cosine") and !eq(metric, "euclidean")) return invalid(a, try fmt(a, "The distance metric {s} is not supported. Supported metrics: cosine, euclidean.", .{try c.encode(a, metric)}));
    if (db.get(bucket) == null) return missing(a, "bucket", b);
    const k = try c.join(a, &.{ "vi", b, n });
    if (db.get(k) != null) return conflict(a, try fmt(a, "A vector index with the name {s} already exists in the vector bucket {s}.", .{ n, b }));
    const id = try fmt(a, arn ++ "{s}/index/{s}", .{ b, n });
    var config = try c.from(a, .{ .indexName = n, .indexArn = id, .creationTime = now, .dimension = dim, .distanceMetric = metric, .dataType = "float32" });
    const keys = get(v, "nonfilterableMetadataKeys");
    if (keys != .null) {
        if (keys != .array) return error.Invalid;
        for (keys.array.items) |key| if (key != .string) return error.Invalid;
        if (keys.array.items.len != 0) try config.object.put(a, "nonfilterableMetadataKeys", keys);
    }
    try db.save(k, try c.encode(a, config));
    return json(a, .{ .indexArn = id });
}
fn put(db: *Store, a: A, prefix: S, dim: usize, v: V) !Response {
    const items = try c.array(v, "vectors");
    for (items) |item| {
        const name = c.str(item, "key") catch return invalid(a, "The vector key must not be empty.");
        const size = (floats(get(item, "data")) catch @as([]const V, &.{})).len;
        if (size == 0) return invalid(a, try fmt(a, "The vector {s} must provide float32 data.", .{try c.encode(a, name)}));
        if (size != dim) return invalid(a, try fmt(a, "The vector {s} has dimension {d}, but the index dimension is {d}.", .{ try c.encode(a, name), size, dim }));
        const values = try components(a, get(item, "data"), dim);
        const meta = get(item, "metadata");
        if (meta != .null and meta != .object) return error.Invalid;
        const data = try std.json.Stringify.valueAlloc(a, .{ .key = name, .metadata = if (meta == .object and meta.object.count() != 0) meta else null }, .{ .emit_null_optional_fields = false });
        try db.saveVector(try std.mem.concat(a, u8, &.{ prefix, name }), data, values);
    }
    return c.empty();
}
pub fn handle(db: *Store, a: A, target: S, request: c.Request, io: std.Io) !Response {
    const wire_target = request.header("x-amz-target");
    const op = Operation.of(target) orelse return fault(a, .bad_request, "UnknownOperationException", try fmt(a, "Unknown S3 Vectors operation: {s}", .{if (wire_target.len > 0) wire_target else target}));
    const v = try c.requestObject(a, request.body);
    if (op == .ListVectorBuckets) return list(db, a, op, "vb/", v);
    const b = text(v, "vectorBucketName");
    const bucket = try c.join(a, &.{ "vb", b });
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    if (op == .CreateVectorBucket) {
        if (!validName(b)) return invalidName(a, "bucket", b);
        const id = try fmt(a, arn ++ "{s}", .{b});
        var profile = try c.from(a, .{ .vectorBucketName = b, .vectorBucketArn = id, .creationTime = now });
        const encryption = get(v, "encryptionConfiguration");
        if (encryption != .null) {
            const algorithm = text(encryption, "sseAlgorithm");
            if (encryption != .object or (algorithm.len != 0 and !eq(algorithm, "AES256") and !eq(algorithm, "aws:kms"))) return invalid(a, try fmt(a, "The server side encryption algorithm {s} is not supported.", .{try c.encode(a, algorithm)}));
            try profile.object.put(a, "encryptionConfiguration", encryption);
        }
        if (db.get(bucket) != null) return conflict(a, try fmt(a, "A vector bucket with the name {s} already exists.", .{b}));
        try db.saveDocument(bucket, try c.encode(a, profile));
        return json(a, .{ .vectorBucketArn = id });
    }
    // Match the Go handler's validation order even for absent resources.
    switch (op) {
        .CreateVectorIndex => return createIndex(db, a, bucket, b, v, now),
        .PutVectors => if ((c.array(v, "vectors") catch @as([]const V, &.{})).len == 0) return invalid(a, "At least one vector is required."),
        .DeleteVectors => if ((c.array(v, "keys") catch @as([]const V, &.{})).len == 0) return invalid(a, "At least one vector key is required."),
        .SearchVectors => {
            if ((floats(get(v, "queryVector")) catch @as([]const V, &.{})).len == 0) return invalid(a, "A queryVector with float32 data is required.");
            _ = c.optionalNumber(v, "topK", 10, std.math.maxInt(i64)) catch return invalid(a, "topK must be greater than 0.");
        },
        else => {},
    }
    const info = db.get(bucket) orelse return missing(a, "bucket", b);
    const indices = try c.join(a, &.{ "vi", b, "" });
    switch (op) {
        .GetVectorBucket => return json(a, .{ .vectorBucket = try c.parse(a, info) }),
        .ListVectorIndexes => return list(db, a, op, indices, v),
        .DeleteVectorBucket => {
            if ((try db.keys(a, indices)).len > 0) return conflict(a, try fmt(a, "The vector bucket {s} still contains vector indexes. Delete them before deleting the bucket.", .{b}));
            try db.remove(bucket);
            return c.empty();
        },
        else => {},
    }
    const n = text(v, "indexName");
    const index = try c.join(a, &.{ "vi", b, n });
    const prefix = try c.join(a, &.{ "vec", b, n, "" });
    const config = try c.parse(a, db.get(index) orelse return missing(a, "index", n));
    const dim = try c.number(config, "dimension", 1, 4096);
    switch (op) {
        .GetVectorIndex => return json(a, .{ .index = config }),
        .DeleteVectorIndex => {
            try c.removePrefix(db, a, prefix);
            try db.remove(index);
            return c.empty();
        },
        .ListVectors => return list(db, a, op, prefix, v),
        .PutVectors => return put(db, a, prefix, dim, v),
        .GetVectors, .DeleteVectors => {
            const keys = c.array(v, "keys") catch &.{};
            const projection = try Projection.of(v, op);
            var items: std.ArrayList(V) = .empty;
            for (keys) |name| {
                if (name != .string) return error.Invalid;
                const k = try std.mem.concat(a, u8, &.{ prefix, name.string });
                if (op == .DeleteVectors) try db.remove(k) else if (db.map.get(k)) |entry| try items.append(a, try projection.read(a, entry));
            }
            return if (op == .DeleteVectors) c.empty() else json(a, .{ .vectors = items.items });
        },
        .SearchVectors => return search(db, a, prefix, dim, config, v, eq(target, "QueryVectors")),
        else => unreachable,
    }
}
