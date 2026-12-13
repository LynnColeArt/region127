//! Kinesis wire behavior of the mounted Flocigo service, including its
//! index-based iterator tokens and per-shard sequence numbers.
const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const Store = c.Store;
const Response = c.Response;
const json = c.json;
const eq = c.eq;
const fmt = c.fmt;
const text = c.text;

const Operation = enum {
    CreateStream,
    DeleteStream,
    ListStreams,
    DescribeStream,
    DescribeStreamSummary,
    ListShards,
    GetShardIterator,
    GetRecords,
    PutRecord,
    PutRecords,
    SplitShard,
    MergeShards,
    UpdateShardCount,
    IncreaseStreamRetentionPeriod,
    DecreaseStreamRetentionPeriod,
};
const prefix = "com.amazonaws.kinesis.v20131202#";
const max_shards = 1000;

fn fault(a: A, comptime code: S, message: S) !Response {
    return c.fault(a, prefix ++ code, message);
}
pub fn invalid(a: A, message: S) !Response {
    return fault(a, "InvalidArgumentException", message);
}
fn expired(a: A, message: S) !Response {
    return fault(a, "ExpiredIteratorException", message);
}
// The Go JSON adapter reads numbers as float64 and truncates towards zero.
// Reject non-finite and out-of-range conversions before the integer cast.
fn requestInt(v: V, name: S) i64 {
    const raw = c.get(v, name);
    if (raw == .integer) return raw.integer;
    const x = c.asFloat(raw) catch return 0;
    if (x < -0x1p63 or x >= 0x1p63) return 0;
    return @intFromFloat(x);
}
fn validName(n: S) bool {
    if (n.len == 0 or n.len > 128) return false;
    for (n) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return false;
    return true;
}
fn shardId(a: A, i: usize) !S {
    return fmt(a, "shardId-{d:0>12}", .{i});
}
fn validShard(shard: S, count: usize) bool {
    if (!c.starts(shard, "shardId-") or shard.len != 20) return false;
    for (shard[8..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    const idx = std.fmt.parseInt(usize, shard[8..], 10) catch return false;
    return idx < count;
}
const Shard = struct {
    ShardId: S,
    SequenceNumberRange: struct { StartingSequenceNumber: S = "1", EndingSequenceNumber: S = "" } = .{},
    HashKeyRange: struct { StartingHashKey: i64, EndingHashKey: i64 },
};
// Go converts each positive big.Int boundary to the low signed 64 bits.
fn low(x: u256) i64 {
    return @bitCast(@as(u64, @truncate(x)));
}
fn describe(db: *Store, a: A, op: Operation, n: S, count: usize) !Response {
    const total = @as(u256, 1) << 128;
    const width = (total + count - 1) / count;
    const shards = try a.alloc(Shard, count);
    for (shards, 0..) |*shard, i| {
        shard.* = .{ .ShardId = try shardId(a, i), .HashKeyRange = .{
            .StartingHashKey = low(i * width),
            .EndingHashKey = low(@min(total, (i + 1) * width) - 1),
        } };
    }
    if (op == .ListShards) return json(a, .{ .Shards = shards, .NextToken = "" });
    const hours = try std.fmt.parseInt(i64, db.get(try c.join(a, &.{ "retention", n })) orelse "24", 10);
    const desc = .{ .StreamName = n, .StreamARN = try fmt(a, "arn:aws:kinesis:us-east-1:000000000000:stream/{s}", .{n}), .StreamStatus = "ACTIVE", .StreamModeDetails = .{ .StreamMode = "PROVISIONED" }, .Shards = shards, .RetentionPeriodHours = hours, .HasMoreShards = false };
    return if (op == .DescribeStreamSummary) json(a, .{ .StreamDescriptionSummary = desc }) else json(a, .{ .StreamDescription = desc });
}

// SDK clients require the full unsigned boundaries as decimal strings.
// The compatibility route above exposes the low signed bits returned by Go.
fn sdkDescription(db: *Store, a: A, op: Operation, n: S, count: usize, created_ms: i64) !Response {
    const hours = try std.fmt.parseInt(i64, db.get(try c.join(a, &.{ "retention", n })) orelse "24", 10);
    var desc = try c.from(a, .{
        .StreamName = n,
        .StreamARN = try fmt(a, "arn:aws:kinesis:us-east-1:000000000000:stream/{s}", .{n}),
        .StreamStatus = "ACTIVE",
        .StreamModeDetails = .{ .StreamMode = "PROVISIONED" },
        .StreamCreationTimestamp = @as(f64, @floatFromInt(created_ms)) / 1000.0,
        .RetentionPeriodHours = hours,
        .EnhancedMonitoring = [_]V{},
    });
    if (op == .DescribeStreamSummary) {
        try desc.object.put(a, "OpenShardCount", .{ .integer = @intCast(count) });
        return json(a, .{ .StreamDescriptionSummary = desc });
    }
    const total = @as(u256, 1) << 128;
    const width = (total + count - 1) / count;
    var shards = V{ .array = .init(a) };
    for (0..count) |i| {
        try shards.array.append(try c.from(a, .{
            .ShardId = try shardId(a, i),
            .SequenceNumberRange = .{ .StartingSequenceNumber = "1" },
            .HashKeyRange = .{
                .StartingHashKey = try fmt(a, "{d}", .{i * width}),
                .EndingHashKey = try fmt(a, "{d}", .{@min(total, (i + 1) * width) - 1}),
            },
        }));
    }
    if (op == .ListShards) return json(a, .{ .Shards = shards });
    try desc.object.put(a, "Shards", shards);
    try desc.object.put(a, "HasMoreShards", .{ .bool = false });
    return json(a, .{ .StreamDescription = desc });
}

const Iterator = struct {
    v: u8 = 1,
    s: S,
    h: S,
    e: usize = 0,
    fn encode(self: Iterator, a: A) !S {
        return c.base64(a, try c.encode(a, self));
    }
    fn decode(a: A, token: S) !Iterator {
        const bytes = try c.decodeToken(a, token);
        const it = try std.json.parseFromSliceLeaky(Iterator, a, bytes, .{ .ignore_unknown_fields = true });
        if (!validName(it.s) or it.h.len == 0 or it.e > std.math.maxInt(i64)) return error.Invalid;
        return it;
    }
};

fn recordKey(a: A, n: S, shard: S, index: usize) !S {
    return fmt(a, "record/{s}/{s}/{d}", .{ n, shard, index });
}
fn length(db: *Store, a: A, n: S, shard: S) !usize {
    const key = try c.join(a, &.{ "length", n, shard });
    return std.fmt.parseInt(usize, db.get(key) orelse "0", 10);
}

fn iterator(db: *Store, a: A, n: S, count: usize, v: V) !Response {
    const shard = text(v, "ShardId");
    if (!validShard(shard, count)) return invalid(a, try fmt(a, "Shard {s} not in stream {s}.", .{ shard, n }));
    const typ = text(v, "ShardIteratorType");
    const len = try length(db, a, n, shard);
    var it = Iterator{ .s = n, .h = shard };
    if (eq(typ, "LATEST")) it.e = len else if (eq(typ, "AT_SEQUENCE_NUMBER") or eq(typ, "AFTER_SEQUENCE_NUMBER")) {
        const raw = text(v, "StartingSequenceNumber");
        const seq = std.fmt.parseInt(usize, raw, 10) catch 0;
        if (seq >= 2 and seq - 2 < len and eq(raw, try fmt(a, "{d:0>20}", .{seq}))) {
            it.e = seq - 2 + @as(usize, @intFromBool(eq(typ, "AFTER_SEQUENCE_NUMBER")));
        }
    } else if (typ.len != 0 and !eq(typ, "TRIM_HORIZON")) return invalid(a, try fmt(a, "Unknown ShardIteratorType {s}.", .{typ}));
    return json(a, .{ .ShardIterator = try it.encode(a) });
}
fn getRecords(db: *Store, a: A, v: V, sdk: bool) !Response {
    var it = Iterator.decode(a, text(v, "ShardIterator")) catch return expired(a, "The provided shard iterator is not valid.");
    const size = db.get(try c.join(a, &.{ "stream", it.s })) orelse return expired(a, "The stream for this iterator no longer exists.");
    if (!validShard(it.h, try std.fmt.parseInt(usize, size, 10))) return expired(a, "The shard for this iterator no longer exists.");
    const len = try length(db, a, it.s, it.h);
    it.e = @min(len, it.e);
    const requested = requestInt(v, "Limit");
    const limit: usize = if (requested > 0 and requested < 1000) @intCast(requested) else 1000;
    const records = try a.alloc(V, @min(limit, len - it.e));
    for (records) |*record| {
        const key = try recordKey(a, it.s, it.h, it.e);
        record.* = try c.parse(a, db.get(key) orelse return error.Invalid);
        if (sdk) {
            // On the SDK endpoint Data already arrived base64 encoded.
            const inner = try c.unbase64(a, c.text(record.*, "Data"));
            if (c.unbase64(a, inner)) |_| {
                try record.object.put(a, "Data", c.string(inner));
            } else |_| {}
        }
        it.e += 1;
    }
    const token = try it.encode(a);
    if (sdk) return json(a, .{ .Records = records, .NextShardIterator = token, .MillisBehindLatest = 0 });
    return json(a, .{ .Records = records, .ShardIterator = token, .MillisBehindLatest = 0 });
}

// Match the service's minimum uint32(hash+index), including wraparound.
// The library's MD5-based selection is not used by cmd/floci.
fn shardIndex(key: S, count: usize) !usize {
    var hash: u32 = 2166136261;
    var points = (try std.unicode.Utf8View.init(key)).iterator();
    while (points.nextCodepoint()) |cp| hash = (hash *% 16777619) ^ cp;
    const wrap = 0 -% hash;
    return if (wrap < count) wrap else 0;
}
const PutResult = struct { ShardId: S, SequenceNumber: S, ErrorCode: ?S = null };
fn putRecord(db: *Store, a: A, n: S, count: usize, v: V, batch: bool) !PutResult {
    const key = text(v, "PartitionKey");
    const shard = try shardId(a, try shardIndex(key, count));
    const index = try length(db, a, n, shard);
    const seq = try fmt(a, "{d:0>20}", .{index + 2});
    // The Go HTTP handler stores Data as UTF-8 bytes, then JSON-encodes
    // those bytes as base64, even when the input was already base64.
    const record = try c.encode(a, .{ .SequenceNumber = seq, .Data = try c.base64(a, text(v, "Data")), .PartitionKey = key, .ApproximateArrivalTimestamp = 0 });
    try db.save(try recordKey(a, n, shard, index), record);
    try db.save(try c.join(a, &.{ "length", n, shard }), try c.encode(a, index + 1));
    return .{ .ShardId = shard, .SequenceNumber = seq, .ErrorCode = if (batch) "" else null };
}

pub fn handle(db: *Store, a: A, target: S, v: V, io: c.Io, sdk: bool) !Response {
    if (target.len == 0) return fault(a, "ResourceNotFoundException", "The request is missing X-Amz-Target.");
    const op = std.meta.stringToEnum(Operation, target) orelse return fault(a, "ResourceNotFoundException", try fmt(a, "Unknown target: {s}", .{target}));
    const n = text(v, "StreamName");
    const k = try c.join(a, &.{ "stream", n });
    switch (op) {
        .ListStreams => {
            const names = try db.keys(a, "stream/");
            for (names) |*name| name.* = name.*[7..];
            return json(a, .{ .StreamNames = names, .HasMoreStreams = false });
        },
        .CreateStream => {
            if (!validName(n)) return invalid(a, "StreamName must match [a-zA-Z0-9_.-]+ and be 1..128 chars.");
            const count = @max(1, requestInt(v, "ShardCount"));
            if (count > max_shards) return invalid(a, try fmt(a, "ShardCount {d} exceeds limit 1000.", .{count}));
            if (db.get(k) != null) return fault(a, "ResourceInUseException", try fmt(a, "Stream {s} already exists.", .{n}));
            try db.save(k, try c.encode(a, count));
            db.map.getPtr(k).?.modified_ms = c.Io.Timestamp.now(io, .real).toMilliseconds();
            return .{};
        },
        .GetRecords => return getRecords(db, a, v, sdk),
        .SplitShard => return json(a, .{ .ShardId = text(v, "ShardId") }),
        .MergeShards => return c.empty(),
        else => {},
    }
    const size = db.get(k) orelse return fault(a, "ResourceNotFoundException", try fmt(a, "Stream {s} not found.", .{n}));
    const count = try std.fmt.parseInt(usize, size, 10);
    switch (op) {
        .DescribeStream, .DescribeStreamSummary, .ListShards => {
            if (sdk) return sdkDescription(db, a, op, n, count, db.map.get(k).?.modified_ms);
            return describe(db, a, op, n, count);
        },
        .IncreaseStreamRetentionPeriod, .DecreaseStreamRetentionPeriod => {
            const hours = requestInt(v, "RetentionPeriodHours");
            try db.save(try c.join(a, &.{ "retention", n }), try c.encode(a, if (hours != 0) hours else 24));
            return .{};
        },
        .UpdateShardCount => return json(a, .{ .CurrentShardCount = count }),
        .DeleteStream => {
            try db.remove(try c.join(a, &.{ "retention", n }));
            for ([_]S{ "record", "length" }) |collection| try c.removePrefix(db, a, try c.join(a, &.{ collection, n, "" }));
            try db.remove(k);
            return .{};
        },
        .PutRecord => return c.toJson(a, try putRecord(db, a, n, count, v, false)),
        .PutRecords => {
            const records = c.array(v, "Records") catch &.{};
            const result = try a.alloc(PutResult, records.len);
            for (records, result) |rec, *out| out.* = try putRecord(db, a, n, count, rec, !sdk);
            return c.toJson(a, .{ .Records = result, .FailedRecordCount = 0 });
        },
        .GetShardIterator => return iterator(db, a, n, count, v),
        else => unreachable,
    }
}
