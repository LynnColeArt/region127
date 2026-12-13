const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const Response = c.Response;
const Store = c.Store;
const eq = c.eq;
const join = c.join;
const parse = c.parse;
const encode = c.encode;
const field = c.field;
const str = c.str;
const nameOf = c.nameOf;
const array = c.array;
const json = c.json;
const jerr = c.jerr;
const missing = c.missing;
const unknown = c.unknown;
const empty = c.empty;
const list = c.list;
const number = c.number;
const optionalNumber = c.optionalNumber;
const removePrefix = c.removePrefix;

fn components(a: A, v: V, dim: usize) ![]f64 {
    const values = try array(v, "float32");
    if (values.len != dim) return error.Invalid;
    const result = try a.alloc(f64, dim);
    for (values, result) |x, *out| {
        out.* = switch (x) {
            .integer => @floatFromInt(x.integer),
            .float => x.float,
            else => return error.Invalid,
        };
        if (!std.math.isFinite(out.*) or @abs(out.*) > std.math.floatMax(f32)) return error.Invalid;
    }
    return result;
}
const Match = struct {
    key: S,
    distance: f64,
    fn less(_: void, x: Match, y: Match) bool {
        return if (x.distance == y.distance) std.mem.lessThan(u8, x.key, y.key) else x.distance < y.distance;
    }
};
pub fn handle(db: *Store, a: A, op: S, v: V) !Response {
    if (eq(op, "ListVectorBuckets")) return json(a, .{ .vectorBuckets = try list(db, a, "vb/") });
    const b = try nameOf(v, "vectorBucketName");
    const bucket = try join(a, &.{ "vb", b });
    if (eq(op, "CreateVectorBucket")) {
        if (db.get(bucket) != null) return jerr(a, "ConflictException");
        try db.save(bucket, try encode(a, .{ .vectorBucketName = b }));
        return empty();
    }
    const info = db.get(bucket) orelse return missing(a);
    const indices = try join(a, &.{ "vi", b, "" });
    if (eq(op, "GetVectorBucket")) return json(a, .{ .vectorBucket = try parse(a, info) });
    if (eq(op, "ListIndexes") or eq(op, "ListVectorIndexes")) return json(a, .{ .indexes = try list(db, a, indices) });
    if (eq(op, "DeleteVectorBucket")) {
        if ((try db.keys(a, indices)).len != 0) return jerr(a, "ConflictException");
        try db.remove(bucket);
        return empty();
    }
    const n = try nameOf(v, "indexName");
    const index = try join(a, &.{ "vi", b, n });
    const prefix = try join(a, &.{ "vec", b, n, "" });
    if (eq(op, "CreateIndex") or eq(op, "CreateVectorIndex")) {
        if (db.get(index) != null) return jerr(a, "ConflictException");
        _ = try number(v, "dimension", 1, 4096);
        const metric = try str(v, "distanceMetric");
        if (!eq(metric, "cosine") and !eq(metric, "euclidean")) return error.Invalid;
        try db.save(index, try encode(a, v));
        return empty();
    }
    const config = try parse(a, db.get(index) orelse return missing(a));
    if (eq(op, "GetIndex") or eq(op, "GetVectorIndex")) return json(a, .{ .index = config });
    if (eq(op, "DeleteIndex") or eq(op, "DeleteVectorIndex")) {
        try removePrefix(db, a, prefix);
        try db.remove(index);
        return empty();
    }
    const dim = try number(config, "dimension", 1, 4096);
    if (eq(op, "PutVectors")) {
        const items = try array(v, "vectors");
        for (items) |item| {
            _ = try str(item, "key");
            _ = try components(a, try field(item, "data"), dim);
        }
        for (items) |item| try db.save(try std.mem.concat(a, u8, &.{ prefix, try str(item, "key") }), try encode(a, item));
        return empty();
    }
    if (eq(op, "ListVectors")) return json(a, .{ .vectors = try list(db, a, prefix) });
    if (eq(op, "GetVectors") or eq(op, "DeleteVectors")) {
        var items: std.ArrayList(V) = .empty;
        for (try array(v, "keys")) |name| {
            if (name != .string) return error.Invalid;
            const k = try std.mem.concat(a, u8, &.{ prefix, name.string });
            if (eq(op, "DeleteVectors")) try db.remove(k) else if (db.get(k)) |data| try items.append(a, try parse(a, data));
        }
        if (eq(op, "DeleteVectors")) return empty();
        return json(a, .{ .vectors = items.items });
    }
    if (eq(op, "QueryVectors") or eq(op, "SearchVectors")) {
        const query = try components(a, try field(v, "queryVector"), dim);
        const top = try optionalNumber(v, "topK", 10, 1000);
        const cosine = eq(try str(config, "distanceMetric"), "cosine");
        var matches: std.ArrayList(Match) = .empty;
        for (try list(db, a, prefix)) |item| {
            const data = try components(a, try field(item, "data"), dim);
            var dot: f64 = 0;
            var x2: f64 = 0;
            var y2: f64 = 0;
            var diff: f64 = 0;
            for (query, data) |x, y| {
                dot += x * y;
                x2 += x * x;
                y2 += y * y;
                diff += (x - y) * (x - y);
            }
            const distance = if (!cosine) @sqrt(diff) else if (x2 * y2 == 0) 1 else 1 - dot / @sqrt(x2 * y2);
            try matches.append(a, .{ .key = try str(item, "key"), .distance = distance });
        }
        std.mem.sort(Match, matches.items, {}, Match.less);
        return json(a, .{ .vectors = matches.items[0..@min(matches.items.len, top)] });
    }
    return unknown(a);
}
