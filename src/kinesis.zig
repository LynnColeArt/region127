const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const fmt = c.fmt;
const V = c.V;
const Response = c.Response;
const Store = c.Store;
const eq = c.eq;
const join = c.join;
const parse = c.parse;
const encode = c.encode;
const str = c.str;
const nameOf = c.nameOf;
const array = c.array;
const json = c.json;
const jerr = c.jerr;
const missing = c.missing;
const unknown = c.unknown;
const empty = c.empty;
const next = c.next;
const optionalNumber = c.optionalNumber;
const removePrefix = c.removePrefix;

fn shardId(a: A, i: usize) !S {
    return fmt(a, "shardId-{d:0>12}", .{i});
}
fn putRecord(db: *Store, a: A, n: S, count: usize, v: V) !V {
    const key = try str(v, "PartitionKey");
    const data = try str(v, "Data");
    const id = try next(db, a);
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(key, &digest, .{});
    const hash = std.mem.readInt(u128, &digest, .big);
    const idx: usize = @intCast((@as(u256, hash) * count) >> 128);
    const shard = try shardId(a, idx);
    // Flocigo serializes the UTF-8 request Data as a Go []byte.
    const enc = std.base64.standard.Encoder;
    const bytes = try a.alloc(u8, enc.calcSize(data.len));
    const record = try encode(a, .{ .PartitionKey = key, .Data = enc.encode(bytes, data), .SequenceNumber = id });
    try db.save(try join(a, &.{ "record", n, shard, id }), record);
    return parse(a, try encode(a, .{ .ShardId = shard, .SequenceNumber = id }));
}
pub fn handle(db: *Store, a: A, op: S, v: V) !Response {
    if (eq(op, "ListStreams")) {
        const names = try db.keys(a, "stream/");
        for (names) |*name| name.* = name.*[7..];
        return json(a, .{ .StreamNames = names, .HasMoreStreams = false });
    }
    if (eq(op, "GetRecords")) {
        const token = try str(v, "ShardIterator");
        const cur = try parse(a, token);
        const n = try nameOf(cur, "stream");
        const shard = try nameOf(cur, "shard");
        if (db.get(try join(a, &.{ "stream", n })) == null) return missing(a);
        const p = try join(a, &.{ "record", n, shard, "" });
        const limit = try optionalNumber(v, "Limit", 10000, 10000);
        var last = try str(cur, "after");
        var items: std.ArrayList(V) = .empty;
        for (try db.keys(a, p)) |key| {
            if (std.mem.order(u8, key[p.len..], last) != .gt) continue;
            try items.append(a, try parse(a, db.get(key).?));
            last = key[p.len..];
            if (items.items.len == limit) break;
        }
        const token_out = try encode(a, .{ .stream = n, .shard = shard, .after = last });
        return json(a, .{ .Records = items.items, .ShardIterator = token_out, .NextShardIterator = token_out, .MillisBehindLatest = 0 });
    }
    const n = try nameOf(v, "StreamName");
    const k = try join(a, &.{ "stream", n });
    if (eq(op, "CreateStream")) {
        if (db.get(k) != null) return jerr(a, "ResourceInUseException");
        try db.save(k, try encode(a, try optionalNumber(v, "ShardCount", 1, 1024)));
        return empty();
    }
    const count = try std.fmt.parseInt(usize, db.get(k) orelse return missing(a), 10);
    const retention = try join(a, &.{ "retention", n });
    const hours = try std.fmt.parseInt(usize, db.get(retention) orelse "24", 10);
    if (eq(op, "IncreaseStreamRetentionPeriod") or eq(op, "DecreaseStreamRetentionPeriod")) {
        try db.save(retention, try encode(a, try optionalNumber(v, "RetentionPeriodHours", 24, 8760)));
        return empty();
    }
    // These three operations are informational stubs in Flocigo.
    if (eq(op, "SplitShard")) return json(a, .{ .ShardId = try str(v, "ShardId") });
    if (eq(op, "MergeShards")) return empty();
    if (eq(op, "UpdateShardCount")) return json(a, .{ .CurrentShardCount = count });
    if (eq(op, "DeleteStream")) {
        try db.remove(retention);
        try removePrefix(db, a, try join(a, &.{ "record", n, "" }));
        try db.remove(k);
        return empty();
    }
    if (eq(op, "PutRecord")) return json(a, try putRecord(db, a, n, count, v));
    if (eq(op, "PutRecords")) {
        const records = try array(v, "Records");
        if (records.len > 500) return error.Invalid;
        const result = try a.alloc(V, records.len);
        for (records, result) |rec, *out| out.* = try putRecord(db, a, n, count, rec);
        return json(a, .{ .Records = result, .FailedRecordCount = 0 });
    }
    if (eq(op, "GetShardIterator")) {
        const shard = try nameOf(v, "ShardId");
        const kind = try str(v, "ShardIteratorType");
        const after = if (eq(kind, "LATEST")) try fmt(a, "{d:0>20}", .{db.id}) else if (eq(kind, "TRIM_HORIZON")) "0" else if (eq(kind, "AFTER_SEQUENCE_NUMBER")) try str(v, "StartingSequenceNumber") else return error.Invalid;
        return json(a, .{ .ShardIterator = try encode(a, .{ .stream = n, .shard = shard, .after = after }) });
    }
    const arn = try fmt(a, "arn:aws:kinesis:us-east-1:123456789012:stream/{s}", .{n});
    if (eq(op, "DescribeStreamSummary")) return json(a, .{ .StreamDescriptionSummary = .{ .StreamName = n, .StreamARN = arn, .StreamStatus = "ACTIVE", .RetentionPeriodHours = hours, .OpenShardCount = count } });
    const shards = try a.alloc(V, count);
    for (shards, 0..) |*shard, i| shard.* = try parse(a, try encode(a, .{ .ShardId = try shardId(a, i) }));
    if (eq(op, "ListShards")) return json(a, .{ .Shards = shards });
    if (eq(op, "DescribeStream")) return json(a, .{ .StreamDescription = .{ .StreamName = n, .StreamARN = arn, .Shards = shards, .StreamStatus = "ACTIVE", .RetentionPeriodHours = hours, .HasMoreShards = false } });
    return unknown(a);
}
