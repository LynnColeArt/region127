//! CloudWatch Logs JSON 1.1 service. Groups, streams and events share the
//! same retained store as the other services. Large log volumes are bounded
//! by the configured store limits rather than an unbounded background index.
const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const Store = c.Store;
const Response = c.Response;
const eq = c.eq;
const fmt = c.fmt;

pub const prefix = "Logs_20140328.";
const account = "000000000000";
const max_events = 10_000;

pub fn invalid(a: A, message: S) !Response {
    return fault(a, "InvalidParameterException", message);
}
fn fault(a: A, code: S, message: S) !Response {
    var response = try c.fault(a, code, message);
    response.mime = c.json11;
    return response;
}
fn notFound(a: A) !Response {
    return fault(a, "ResourceNotFoundException", "The specified log group does not exist.");
}
fn streamNotFound(a: A) !Response {
    return fault(a, "ResourceNotFoundException", "The specified log stream does not exist.");
}
fn alreadyExists(a: A, what: S, name: S) !Response {
    return fault(a, "ResourceAlreadyExistsException", try fmt(a, "The specified {s} already exists: {s}", .{ what, name }));
}

fn hex(a: A, s: S) !S {
    const out = try a.alloc(u8, s.len * 2);
    const chars = "0123456789abcdef";
    for (s, 0..) |b, i| {
        out[i * 2] = chars[b >> 4];
        out[i * 2 + 1] = chars[b & 15];
    }
    return out;
}

fn groupKey(a: A, name: S) !S {
    return std.mem.concat(a, u8, &.{ "logs/group/", try hex(a, name) });
}
fn streamPrefix(a: A, group: S) !S {
    return std.mem.concat(a, u8, &.{ "logs/stream/", try hex(a, group), "/" });
}
fn streamKey(a: A, group: S, stream: S) !S {
    return std.mem.concat(a, u8, &.{ try streamPrefix(a, group), try hex(a, stream) });
}
fn countKey(a: A, group: S, stream: S) !S {
    return std.mem.concat(a, u8, &.{ "logs/count/", try hex(a, group), "/", try hex(a, stream) });
}
fn eventPrefix(a: A, group: S, stream: S) !S {
    return std.mem.concat(a, u8, &.{ "logs/event/", try hex(a, group), "/", try hex(a, stream), "/" });
}
fn eventKey(a: A, group: S, stream: S, seq: u64) !S {
    return fmt(a, "{s}{d:0>20}", .{ try eventPrefix(a, group, stream), seq });
}
fn tagPrefix(a: A, group: S) !S {
    return std.mem.concat(a, u8, &.{ "logs/tag/", try hex(a, group), "/" });
}
fn tagKey(a: A, group: S, name: S) !S {
    return std.mem.concat(a, u8, &.{ try tagPrefix(a, group), try hex(a, name) });
}
fn expireKey(a: A, group: S) !S {
    return std.mem.concat(a, u8, &.{ "logs/expire/", try hex(a, group) });
}

fn validGroup(name: S) bool {
    if (name.len == 0 or name.len > 512) return false;
    for (name) |ch| switch (ch) {
        '.', '_', '/', '#', '-', 'A'...'Z', 'a'...'z', '0'...'9' => {},
        else => return false,
    };
    return true;
}
fn validStream(name: S) bool {
    return name.len >= 1 and name.len <= 512 and std.mem.findScalar(u8, name, ':') == null and
        std.mem.findScalar(u8, name, '*') == null;
}
fn arnGroup(arn: S) ?S {
    const marker = ":log-group:";
    const at = std.mem.find(u8, arn, marker) orelse return null;
    var name = arn[at + marker.len ..];
    if (std.mem.endsWith(u8, name, ":*")) name = name[0 .. name.len - 2];
    return if (name.len == 0) null else name;
}
fn requestGroup(req: V) ?S {
    var name = c.text(req, "logGroupName");
    if (name.len == 0) name = c.text(req, "logGroupIdentifier");
    if (name.len == 0) name = c.text(req, "resourceIdentifier");
    if (name.len == 0) return null;
    if (std.mem.find(u8, name, ":log-group:")) |_| return arnGroup(name);
    return name;
}
fn requestStream(name: S) S {
    if (std.mem.find(u8, name, ":log-stream:")) |at| return name[at + ":log-stream:".len ..];
    return name;
}

const Group = struct {
    name: S,
    created: i64,
    retention: ?i64 = null,
    class: S = "STANDARD",
    deletion_protection: bool = false,
    kms: ?S = null,
};
fn loadGroup(db: *Store, a: A, name: S) !?Group {
    const raw = db.get(try groupKey(a, name)) orelse return null;
    return try std.json.parseFromSliceLeaky(Group, a, raw, .{ .allocate = .alloc_always });
}
fn saveGroup(db: *Store, a: A, group: Group) !void {
    try db.save(try groupKey(a, group.name), try c.encode(a, group));
}

const Stream = struct {
    name: S,
    created: i64,
    first: ?i64 = null,
    last: ?i64 = null,
    ingest: ?i64 = null,
    bytes: usize = 0,
    token: S = "",
};
fn loadStream(db: *Store, a: A, key: S) !Stream {
    return std.json.parseFromSliceLeaky(Stream, a, db.get(key) orelse return error.Invalid, .{ .allocate = .alloc_always });
}
fn saveStream(db: *Store, a: A, group: S, stream: Stream) !void {
    try db.save(try streamKey(a, group, stream.name), try c.encode(a, stream));
}

const Event = struct {
    id: S,
    timestamp: i64,
    message: S,
    ingestion: i64,
    seq: u64 = 0,
};
fn loadEvent(db: *Store, a: A, key: S) !Event {
    var event = try std.json.parseFromSliceLeaky(Event, a, db.get(key) orelse return error.Invalid, .{ .allocate = .alloc_always });
    const slash = std.mem.findScalarLast(u8, key, '/') orelse return error.Invalid;
    event.seq = std.fmt.parseInt(u64, key[slash + 1 ..], 10) catch 0;
    return event;
}

fn readCount(db: *Store, a: A, group: S, stream: S) !u64 {
    return std.fmt.parseInt(u64, db.get(try countKey(a, group, stream)) orelse "0", 10) catch 0;
}
fn writeCount(db: *Store, a: A, group: S, stream: S, count: u64) !void {
    try db.save(try countKey(a, group, stream), try fmt(a, "{d}", .{count}));
}

fn tags(db: *Store, a: A, group: S) !V {
    var object = c.object();
    for (try db.keys(a, try tagPrefix(a, group))) |key| {
        const prefix_len = (try tagPrefix(a, group)).len;
        const encoded = key[prefix_len..];
        const raw = try a.alloc(u8, encoded.len / 2);
        _ = std.fmt.hexToBytes(raw, encoded) catch continue;
        try object.object.put(a, raw, c.string(db.get(key).?));
    }
    return object;
}
fn tag(db: *Store, a: A, group: S, name: S, value: S) !void {
    try db.save(try tagKey(a, group, name), value);
}
fn untag(db: *Store, a: A, group: S, name: S) !void {
    try db.remove(try tagKey(a, group, name));
}

fn storedBytes(db: *Store, a: A, group: S) !usize {
    var total: usize = 0;
    for (try db.keys(a, try streamPrefix(a, group))) |key| {
        const stream = loadStream(db, a, key) catch continue;
        total += stream.bytes;
    }
    return total;
}

fn sortEvents(items: []Event) void {
    std.mem.sort(Event, items, {}, struct {
        fn less(_: void, x: Event, y: Event) bool {
            return x.timestamp < y.timestamp or (x.timestamp == y.timestamp and x.seq < y.seq);
        }
    }.less);
}

fn eventArray(a: A, items: []const Event, with_stream: ?S) !V {
    var out = V{ .array = .init(a) };
    for (items) |event| {
        var node = try c.from(a, .{
            .eventId = event.id,
            .timestamp = event.timestamp,
            .message = event.message,
            .ingestionTime = event.ingestion,
        });
        if (with_stream) |name| try node.object.put(a, "logStreamName", c.string(name));
        try out.array.append(node);
    }
    return out;
}

fn parseIndex(token: S, marker: u8) !usize {
    if (token.len < 2 or token[0] != marker or token[1] != '/') return error.InvalidToken;
    return std.fmt.parseInt(usize, token[2..], 10) catch error.InvalidToken;
}

fn createGroup(db: *Store, a: A, io: c.Io, req: V) !Response {
    const name = requestGroup(req) orelse return invalid(a, "logGroupName is required.");
    if (!validGroup(name)) return invalid(a, "Invalid logGroupName.");
    if (try loadGroup(db, a, name) != null) return alreadyExists(a, "log group", name);
    const class = c.text(req, "logGroupClass");
    if (class.len != 0 and !eq(class, "STANDARD") and !eq(class, "INFREQUENT_ACCESS") and !eq(class, "DELIVERY"))
        return invalid(a, "Invalid logGroupClass.");
    var retention_days: ?i64 = null;
    if (req.object.get("retentionInDays")) |value| {
        if (value != .integer or value.integer < 1 or value.integer > 3653) return invalid(a, "Invalid retentionInDays.");
        retention_days = value.integer;
    }
    try saveGroup(db, a, .{
        .name = name,
        .created = c.Io.Timestamp.now(io, .real).toMilliseconds(),
        .retention = retention_days,
        .class = if (class.len == 0) "STANDARD" else class,
        .deletion_protection = c.boolean(req, "deletionProtectionEnabled"),
        .kms = if (c.text(req, "kmsKeyId").len != 0) c.text(req, "kmsKeyId") else null,
    });
    if (req.object.get("tags")) |value| if (value == .object) {
        var it = value.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .string) return invalid(a, "Tags must be strings.");
            try tag(db, a, name, entry.key_ptr.*, entry.value_ptr.string);
        }
    };
    return c.empty();
}

fn deleteGroup(db: *Store, a: A, req: V) !Response {
    const name = requestGroup(req) orelse return invalid(a, "logGroupName is required.");
    const group = (try loadGroup(db, a, name)) orelse return notFound(a);
    if (group.deletion_protection) return fault(a, "ValidationException", "The specified log group has deletion protection enabled.");
    for (try db.keys(a, try streamPrefix(a, name))) |key| {
        const stream = loadStream(db, a, key) catch continue;
        try removeStream(db, a, name, stream.name);
    }
    for (try db.keys(a, try tagPrefix(a, name))) |key| try db.remove(key);
    try db.remove(try expireKey(a, name));
    try db.remove(try groupKey(a, name));
    return c.empty();
}

fn removeStream(db: *Store, a: A, group: S, stream: S) !void {
    for (try db.keys(a, try eventPrefix(a, group, stream))) |key| try db.remove(key);
    try db.remove(try countKey(a, group, stream));
    try db.remove(try streamKey(a, group, stream));
}

fn createStream(db: *Store, a: A, io: c.Io, req: V) !Response {
    const group = requestGroup(req) orelse return invalid(a, "logGroupName is required.");
    const name = requestStream(c.text(req, "logStreamName"));
    if (!validStream(name)) return invalid(a, "Invalid logStreamName.");
    if (try loadGroup(db, a, group) == null) return notFound(a);
    if (db.get(try streamKey(a, group, name)) != null) return alreadyExists(a, "log stream", name);
    try saveStream(db, a, group, .{
        .name = name,
        .created = c.Io.Timestamp.now(io, .real).toMilliseconds(),
        .token = try c.uuid(a, io),
    });
    return c.empty();
}

fn deleteStream(db: *Store, a: A, req: V) !Response {
    const group = requestGroup(req) orelse return invalid(a, "logGroupName is required.");
    const name = requestStream(c.text(req, "logStreamName"));
    if (!validStream(name)) return invalid(a, "Invalid logStreamName.");
    if (try loadGroup(db, a, group) == null) return notFound(a);
    if (db.get(try streamKey(a, group, name)) == null) return streamNotFound(a);
    try removeStream(db, a, group, name);
    return c.empty();
}

fn describeGroups(db: *Store, a: A, req: V, legacy: bool) !Response {
    const name_prefix = c.text(req, "logGroupNamePrefix");
    const class_filter = c.text(req, "logGroupClass");
    if (!legacy and class_filter.len != 0 and !eq(class_filter, "STANDARD") and !eq(class_filter, "INFREQUENT_ACCESS") and !eq(class_filter, "DELIVERY"))
        return invalid(a, "Invalid logGroupClass.");
    var limit: usize = 50;
    if (!legacy) if (req.object.get("limit")) |value| {
        if (value != .integer or value.integer < 1 or value.integer > 50)
            return invalid(a, "Value at 'limit' failed to satisfy constraint: Member must have value between 1 and 50");
        limit = @intCast(value.integer);
    };
    var after: S = "";
    const token = c.text(req, "nextToken");
    if (!legacy and token.len > 0) {
        after = c.decodeToken(a, token) catch return invalid(a, "The specified nextToken is invalid.");
        if (!std.unicode.utf8ValidateSlice(after)) return invalid(a, "The specified nextToken is invalid.");
    }
    var names: std.ArrayList(Group) = .empty;
    for (try db.keys(a, "logs/group/")) |key| {
        const group = std.json.parseFromSliceLeaky(Group, a, db.get(key) orelse continue, .{ .allocate = .alloc_always }) catch continue;
        if (name_prefix.len != 0 and !c.starts(group.name, name_prefix)) continue;
        if (!legacy and class_filter.len != 0 and !eq(group.class, class_filter)) continue;
        if (after.len != 0 and !std.mem.lessThan(u8, after, group.name)) continue;
        try names.append(a, group);
    }
    std.mem.sort(Group, names.items, {}, struct {
        fn less(_: void, x: Group, y: Group) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.less);
    if (legacy) limit = names.items.len;
    const end = @min(limit, names.items.len);
    var out = try c.from(a, .{ .logGroups = V{ .array = .init(a) } });
    for (names.items[0..end]) |group| {
        const base = try fmt(a, "arn:aws:logs:{s}:{s}:log-group:{s}", .{ db.s3_region, account, group.name });
        var node = if (legacy) try c.from(a, .{
            .logGroupName = group.name,
            .createdTime = group.created,
            .arn = base,
            .storedBytes = 0,
            .metricFilterCount = 0,
        }) else try c.from(a, .{
            .logGroupName = group.name,
            .creationTime = group.created,
            .arn = try fmt(a, "{s}:*", .{base}),
            .logGroupArn = base,
            .storedBytes = try storedBytes(db, a, group.name),
            .metricFilterCount = 0,
            .deletionProtectionEnabled = group.deletion_protection,
            .logGroupClass = group.class,
        });
        if (group.retention) |days| try node.object.put(a, "retentionInDays", .{ .integer = days });
        if (group.kms) |kms| try node.object.put(a, "kmsKeyId", c.string(kms));
        try out.object.getPtr("logGroups").?.array.append(node);
    }
    if (end < names.items.len) try out.object.put(a, "nextToken", c.string(try c.base64(a, names.items[end - 1].name)));
    return .{ .body = try c.encode(a, out) };
}

fn describeStreams(db: *Store, a: A, req: V, legacy: bool) !Response {
    const group = requestGroup(req) orelse return invalid(a, "logGroupName is required.");
    const name_prefix = c.text(req, "logStreamNamePrefix");
    const order_by = c.text(req, "orderBy");
    if (!legacy and order_by.len != 0 and !eq(order_by, "LogStreamName") and !eq(order_by, "LastEventTime"))
        return invalid(a, "Invalid orderBy.");
    if (!legacy and eq(order_by, "LastEventTime") and name_prefix.len != 0)
        return invalid(a, "Cannot order by LastEventTime with a logStreamNamePrefix.");
    const descending = !legacy and c.boolean(req, "descending");
    var limit: usize = 50;
    if (!legacy) if (req.object.get("limit")) |value| {
        if (value != .integer or value.integer < 1 or value.integer > 50)
            return invalid(a, "Value at 'limit' failed to satisfy constraint: Member must have value between 1 and 50");
        limit = @intCast(value.integer);
    };
    var start: usize = 0;
    const token = c.text(req, "nextToken");
    if (!legacy and token.len > 0) start = parseIndex(token, 'f') catch return invalid(a, "The specified nextToken is invalid.");
    if (try loadGroup(db, a, group) == null) return notFound(a);
    var streams: std.ArrayList(Stream) = .empty;
    for (try db.keys(a, try streamPrefix(a, group))) |key| {
        const stream = loadStream(db, a, key) catch continue;
        if (name_prefix.len != 0 and !c.starts(stream.name, name_prefix)) continue;
        try streams.append(a, stream);
    }
    std.mem.sort(Stream, streams.items, {}, struct {
        fn less(_: void, x: Stream, y: Stream) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.less);
    if (!legacy and eq(order_by, "LastEventTime")) std.mem.sort(Stream, streams.items, {}, struct {
        fn less(_: void, x: Stream, y: Stream) bool {
            const a_time = x.last orelse std.math.minInt(i64);
            const b_time = y.last orelse std.math.minInt(i64);
            return a_time < b_time or (a_time == b_time and std.mem.lessThan(u8, x.name, y.name));
        }
    }.less);
    if (descending) std.mem.reverse(Stream, streams.items);
    if (legacy) {
        limit = streams.items.len;
        start = 0;
    }
    start = @min(start, streams.items.len);
    const end = @min(start + limit, streams.items.len);
    var out = try c.from(a, .{ .logStreams = V{ .array = .init(a) } });
    for (streams.items[start..end]) |stream| {
        var node = if (legacy) try c.from(a, .{
            .logStreamName = stream.name,
            .createdTime = stream.created,
            .uploadSequenceToken = stream.token,
            .storedBytes = stream.bytes,
        }) else try c.from(a, .{
            .logStreamName = stream.name,
            .arn = try fmt(a, "arn:aws:logs:{s}:{s}:log-group:{s}:log-stream:{s}", .{ db.s3_region, account, group, stream.name }),
            .creationTime = stream.created,
            .uploadSequenceToken = stream.token,
            .storedBytes = stream.bytes,
        });
        if (stream.ingest) |value| try node.object.put(a, "lastIngestionTime", .{ .integer = value });
        if (stream.first) |value| try node.object.put(a, "firstEventTimestamp", .{ .integer = value });
        if (stream.last) |value| try node.object.put(a, "lastEventTimestamp", .{ .integer = value });
        try out.object.getPtr("logStreams").?.array.append(node);
    }
    if (end < streams.items.len) try out.object.put(a, "nextToken", c.string(try fmt(a, "f/{d}", .{end})));
    return .{ .body = try c.encode(a, out) };
}

fn putEvents(db: *Store, a: A, io: c.Io, req: V) !Response {
    const group_name = requestGroup(req) orelse return invalid(a, "logGroupName is required.");
    const stream_name = requestStream(c.text(req, "logStreamName"));
    if (!validStream(stream_name)) return invalid(a, "Invalid logStreamName.");
    const group = (try loadGroup(db, a, group_name)) orelse return notFound(a);
    const stream_key = try streamKey(a, group_name, stream_name);
    var stream = loadStream(db, a, stream_key) catch return streamNotFound(a);
    const list = c.array(req, "logEvents") catch return invalid(a, "logEvents must be a list.");
    if (list.len < 1 or list.len > max_events) return invalid(a, "logEvents must contain between 1 and 10000 entries.");
    const now = c.Io.Timestamp.now(io, .real).toMilliseconds();
    var sequence = try readCount(db, a, group_name, stream_name);
    var min_ts: ?i64 = null;
    var max_ts: ?i64 = null;
    var added: usize = 0;
    for (list) |item| {
        if (item != .object) return invalid(a, "logEvents entries must be objects.");
        const message = c.text(item, "message");
        if (message.len > 262_144) return invalid(a, "Log event messages must be 256 KiB or smaller.");
        var timestamp: i64 = now;
        if (item.object.get("timestamp")) |value| switch (value) {
            .integer => timestamp = value.integer,
            .float => {
                if (!std.math.isFinite(value.float) or value.float < -0x1p63 or value.float >= 0x1p63)
                    return invalid(a, "timestamp is out of range.");
                timestamp = @intFromFloat(value.float);
            },
            else => return invalid(a, "timestamp must be a number."),
        };
        const event = Event{ .id = try c.uuid(a, io), .timestamp = timestamp, .message = message, .ingestion = now, .seq = sequence };
        try db.saveDocument(try eventKey(a, group_name, stream_name, sequence), try c.encode(a, event));
        sequence += 1;
        added += message.len + 26;
        min_ts = if (min_ts) |value| @min(value, timestamp) else timestamp;
        max_ts = if (max_ts) |value| @max(value, timestamp) else timestamp;
    }
    try writeCount(db, a, group_name, stream_name, sequence);
    stream.first = if (stream.first) |value| @min(value, min_ts orelse value) else min_ts;
    stream.last = if (stream.last) |value| @max(value, max_ts orelse value) else max_ts;
    stream.ingest = now;
    stream.bytes += added;
    stream.token = try c.uuid(a, io);
    try saveStream(db, a, group_name, stream);
    if (group.retention) |days| try maybeExpire(db, a, group_name, now, days, false);
    return c.json(a, .{ .nextSequenceToken = stream.token });
}

fn maybeExpire(db: *Store, a: A, group: S, now: i64, days: i64, force: bool) !void {
    const key = try expireKey(a, group);
    const last = std.fmt.parseInt(i64, db.get(key) orelse "0", 10) catch 0;
    if (!force and last != 0 and now >= last and now - last < 1000) return;
    try db.save(key, try fmt(a, "{d}", .{now}));
    try expire(db, a, group, now - days * 86_400_000);
}

fn expire(db: *Store, a: A, group: S, cutoff: i64) !void {
    for (try db.keys(a, try streamPrefix(a, group))) |key| {
        var stream = loadStream(db, a, key) catch continue;
        var first: ?i64 = null;
        var last: ?i64 = null;
        var bytes: usize = 0;
        for (try db.keys(a, try eventPrefix(a, group, stream.name))) |event_key| {
            const event = loadEvent(db, a, event_key) catch continue;
            if (event.timestamp < cutoff) {
                try db.remove(event_key);
                continue;
            }
            first = if (first) |value| @min(value, event.timestamp) else event.timestamp;
            last = if (last) |value| @max(value, event.timestamp) else event.timestamp;
            bytes += event.message.len + 26;
        }
        stream.first = first;
        stream.last = last;
        stream.bytes = bytes;
        try saveStream(db, a, group, stream);
    }
}

fn getEvents(db: *Store, a: A, req: V) !Response {
    const group = requestGroup(req) orelse return invalid(a, "logGroupName is required.");
    const stream_name = requestStream(c.text(req, "logStreamName"));
    if (!validStream(stream_name)) return invalid(a, "Invalid logStreamName.");
    if (try loadGroup(db, a, group) == null) return notFound(a);
    if (db.get(try streamKey(a, group, stream_name)) == null) return streamNotFound(a);
    const start_time: ?i64 = if (req.object.get("startTime")) |value| (if (value == .integer) value.integer else null) else null;
    const end_time: ?i64 = if (req.object.get("endTime")) |value| (if (value == .integer) value.integer else null) else null;
    var limit: usize = max_events;
    if (req.object.get("limit")) |value| {
        if (value != .integer or value.integer < 1) return invalid(a, "limit must be a positive integer.");
        limit = @min(@as(usize, @intCast(value.integer)), max_events);
    }
    const from_head = c.boolean(req, "startFromHead");
    var events: std.ArrayList(Event) = .empty;
    for (try db.keys(a, try eventPrefix(a, group, stream_name))) |key| {
        const event = loadEvent(db, a, key) catch continue;
        if (start_time) |value| if (event.timestamp < value) continue;
        if (end_time) |value| if (event.timestamp > value) continue;
        try events.append(a, event);
    }
    sortEvents(events.items);
    const total = events.items.len;
    var start: usize = 0;
    var end: usize = 0;
    const token = c.text(req, "nextToken");
    if (token.len > 0) {
        if (token[0] == 'f') {
            start = @min(parseIndex(token, 'f') catch return invalid(a, "The specified nextToken is invalid."), total);
            end = start + @min(limit, total - start);
        } else if (token[0] == 'b') {
            end = @min(parseIndex(token, 'b') catch return invalid(a, "The specified nextToken is invalid."), total);
            start = if (end > limit) end - limit else 0;
        } else return invalid(a, "The specified nextToken is invalid.");
    } else if (from_head) {
        end = @min(limit, total);
    } else {
        end = total;
        start = if (total > limit) total - limit else 0;
    }
    return .{ .body = try c.encode(a, .{
        .events = try eventArray(a, events.items[start..end], null),
        .nextForwardToken = try fmt(a, "f/{d}", .{end}),
        .nextBackwardToken = try fmt(a, "b/{d}", .{start}),
    }) };
}

const Pattern = struct {
    terms: []S = &.{},
    alternatives: []S = &.{},
    excluded: []S = &.{},

    fn matches(self: Pattern, message: S) bool {
        for (self.terms) |term| if (std.mem.find(u8, message, term) == null) return false;
        for (self.excluded) |term| if (std.mem.find(u8, message, term) != null) return false;
        if (self.alternatives.len == 0) return true;
        for (self.alternatives) |term| if (std.mem.find(u8, message, term) != null) return true;
        return false;
    }
};

fn parsePattern(a: A, raw: S) !Pattern {
    var terms: std.ArrayList(S) = .empty;
    var alternatives: std.ArrayList(S) = .empty;
    var excluded: std.ArrayList(S) = .empty;
    var index: usize = 0;
    while (index < raw.len) {
        while (index < raw.len and std.ascii.isWhitespace(raw[index])) index += 1;
        if (index == raw.len) break;
        var token: S = undefined;
        if (raw[index] == '"') {
            const end = std.mem.findScalarPos(u8, raw, index + 1, '"') orelse return error.InvalidPattern;
            token = raw[index + 1 .. end];
            index = end + 1;
        } else {
            const start = index;
            while (index < raw.len and !std.ascii.isWhitespace(raw[index])) index += 1;
            token = raw[start..index];
        }
        if (token.len == 0) return error.InvalidPattern;
        if (token[0] == '-') {
            if (token.len == 1) return error.InvalidPattern;
            try excluded.append(a, token[1..]);
        } else if (token[0] == '?') {
            if (token.len == 1) return error.InvalidPattern;
            try alternatives.append(a, token[1..]);
        } else try terms.append(a, token);
    }
    return .{ .terms = terms.items, .alternatives = alternatives.items, .excluded = excluded.items };
}

fn filterEvents(db: *Store, a: A, req: V, legacy: bool) !Response {
    const group = requestGroup(req) orelse return invalid(a, "logGroupName or logGroupIdentifier is required.");
    if (try loadGroup(db, a, group) == null) return notFound(a);
    var names: std.ArrayList(S) = .empty;
    if (req.object.get("logStreamNames")) |value| {
        if (value != .array or value.array.items.len < 1 or value.array.items.len > 100)
            return invalid(a, "logStreamNames must contain between 1 and 100 entries.");
        for (value.array.items) |item| {
            if (item != .string) return invalid(a, "logStreamNames entries must be strings.");
            const name = requestStream(item.string);
            if (!validStream(name)) return invalid(a, "Invalid logStreamName.");
            if (db.get(try streamKey(a, group, name)) == null) return streamNotFound(a);
            try names.append(a, name);
        }
    } else {
        for (try db.keys(a, try streamPrefix(a, group))) |key| {
            const stream = loadStream(db, a, key) catch continue;
            try names.append(a, stream.name);
        }
    }
    const stream_prefix = c.text(req, "logStreamNamePrefix");
    if (stream_prefix.len != 0) {
        var filtered: std.ArrayList(S) = .empty;
        for (names.items) |name| if (c.starts(name, stream_prefix)) try filtered.append(a, name);
        names = filtered;
    }
    var limit: usize = max_events;
    if (req.object.get("limit")) |value| {
        if (value != .integer or value.integer < 1) return invalid(a, "limit must be a positive integer.");
        limit = @min(@as(usize, @intCast(value.integer)), max_events);
    }
    const start_time: ?i64 = if (req.object.get("startTime")) |value| (if (value == .integer) value.integer else null) else null;
    const end_time: ?i64 = if (req.object.get("endTime")) |value| (if (value == .integer) value.integer else null) else null;
    const raw = c.text(req, "filterPattern");
    const pattern = if (legacy or raw.len == 0) null else parsePattern(a, raw) catch return invalid(a, "Invalid filterPattern.");
    const Pair = struct { stream: S, event: Event };
    var matches: std.ArrayList(Pair) = .empty;
    for (names.items) |name| for (try db.keys(a, try eventPrefix(a, group, name))) |key| {
        const event = loadEvent(db, a, key) catch continue;
        if (start_time) |value| if (event.timestamp < value) continue;
        if (end_time) |value| if (event.timestamp > value) continue;
        if (legacy) {
            if (raw.len != 0 and std.mem.find(u8, event.message, raw) == null) continue;
        } else if (pattern) |p| if (!p.matches(event.message)) continue;
        try matches.append(a, .{ .stream = name, .event = event });
    };
    std.mem.sort(Pair, matches.items, {}, struct {
        fn less(_: void, x: Pair, y: Pair) bool {
            return x.event.timestamp < y.event.timestamp or
                (x.event.timestamp == y.event.timestamp and x.event.seq < y.event.seq);
        }
    }.less);
    var start: usize = 0;
    const token = c.text(req, "nextToken");
    if (token.len > 0) start = @min(parseIndex(token, 'f') catch return invalid(a, "The specified nextToken is invalid."), matches.items.len);
    const end = @min(start + limit, matches.items.len);
    var out = V{ .array = .init(a) };
    for (matches.items[start..end]) |pair| {
        var node = try c.from(a, .{
            .eventId = pair.event.id,
            .timestamp = pair.event.timestamp,
            .message = pair.event.message,
            .ingestionTime = pair.event.ingestion,
        });
        if (!legacy) try node.object.put(a, "logStreamName", c.string(pair.stream));
        try out.array.append(node);
    }
    var response = try c.from(a, .{ .events = out });
    if (end < matches.items.len and end > start) try response.object.put(a, "nextToken", c.string(try fmt(a, "f/{d}", .{end})));
    return .{ .body = try c.encode(a, response) };
}

fn retention(db: *Store, a: A, io: c.Io, req: V, remove: bool) !Response {
    const name = requestGroup(req) orelse return invalid(a, "logGroupName is required.");
    var group = (try loadGroup(db, a, name)) orelse return notFound(a);
    if (remove) {
        group.retention = null;
        try db.remove(try expireKey(a, name));
    } else {
        const days = c.get(req, "retentionInDays");
        if (days != .integer or days.integer < 1 or days.integer > 3653) return invalid(a, "Invalid retentionInDays.");
        group.retention = days.integer;
        try maybeExpire(db, a, name, c.Io.Timestamp.now(io, .real).toMilliseconds(), days.integer, true);
    }
    try saveGroup(db, a, group);
    return c.empty();
}

fn deletionProtection(db: *Store, a: A, req: V) !Response {
    const name = c.text(req, "logGroupIdentifier");
    if (name.len == 0) return invalid(a, "logGroupIdentifier is required.");
    const group_name = arnGroup(name) orelse name;
    var group = (try loadGroup(db, a, group_name)) orelse return notFound(a);
    const enabled = c.get(req, "deletionProtectionEnabled");
    if (enabled != .bool) return invalid(a, "deletionProtectionEnabled is required.");
    group.deletion_protection = enabled.bool;
    try saveGroup(db, a, group);
    return c.empty();
}

fn kmsKey(db: *Store, a: A, req: V, remove: bool) !Response {
    const name = requestGroup(req) orelse return invalid(a, "logGroupName or logGroupIdentifier is required.");
    var group = (try loadGroup(db, a, name)) orelse return notFound(a);
    if (remove) {
        group.kms = null;
    } else {
        const key = c.text(req, "kmsKeyId");
        if (key.len == 0) return invalid(a, "kmsKeyId required.");
        group.kms = key;
    }
    try saveGroup(db, a, group);
    return c.empty();
}

fn tagOperation(db: *Store, a: A, req: V, remove: bool) !Response {
    const name = requestGroup(req) orelse return invalid(a, "logGroupName is required.");
    if (try loadGroup(db, a, name) == null) return notFound(a);
    if (remove) {
        for (c.array(req, "tags") catch return invalid(a, "tags is required.")) |key| {
            if (key != .string) return invalid(a, "tags entries must be strings.");
            try untag(db, a, name, key.string);
        }
    } else {
        const values = c.get(req, "tags");
        if (values != .object) return invalid(a, "tags is required.");
        var it = values.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .string) return invalid(a, "Tags must be strings.");
            try tag(db, a, name, entry.key_ptr.*, entry.value_ptr.string);
        }
    }
    return c.empty();
}

fn resourceTags(db: *Store, a: A, req: V, remove: bool) !Response {
    const arn = c.text(req, "resourceArn");
    const name = arnGroup(arn) orelse return invalid(a, "resourceArn must name a log group.");
    if (try loadGroup(db, a, name) == null) return notFound(a);
    if (remove) {
        for (c.array(req, "tagKeys") catch return invalid(a, "tagKeys is required.")) |key| {
            if (key != .string) return invalid(a, "tagKeys entries must be strings.");
            try untag(db, a, name, key.string);
        }
    } else {
        const values = c.get(req, "tags");
        if (values != .object) return invalid(a, "tags is required.");
        var it = values.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .string) return invalid(a, "Tags must be strings.");
            try tag(db, a, name, entry.key_ptr.*, entry.value_ptr.string);
        }
    }
    return c.empty();
}

fn listTags(db: *Store, a: A, req: V, resource: bool) !Response {
    const name = if (resource) blk: {
        const arn = c.text(req, "resourceArn");
        break :blk arnGroup(arn) orelse return invalid(a, "resourceArn must name a log group.");
    } else requestGroup(req) orelse return invalid(a, "logGroupName is required.");
    if (try loadGroup(db, a, name) == null) return notFound(a);
    return c.json(a, .{ .tags = try tags(db, a, name) });
}

fn handleTagRequest(db: *Store, a: A, op: S, req: V) !Response {
    if (eq(op, "TagLogGroup")) return tagOperation(db, a, req, false);
    if (eq(op, "UntagLogGroup")) return tagOperation(db, a, req, true);
    if (eq(op, "ListTagsLogGroup")) return listTags(db, a, req, false);
    if (eq(op, "TagResource")) return resourceTags(db, a, req, false);
    if (eq(op, "UntagResource")) return resourceTags(db, a, req, true);
    return listTags(db, a, req, true);
}

fn resolveOp(db: *Store, a: A, io: c.Io, op: S, req: V, legacy: bool) !Response {
    if (eq(op, "CreateLogGroup")) return createGroup(db, a, io, req);
    if (eq(op, "DeleteLogGroup")) return deleteGroup(db, a, req);
    if (eq(op, "DescribeLogGroups")) return describeGroups(db, a, req, legacy);
    if (eq(op, "CreateLogStream")) return createStream(db, a, io, req);
    if (eq(op, "DeleteLogStream")) return deleteStream(db, a, req);
    if (eq(op, "DescribeLogStreams")) return describeStreams(db, a, req, legacy);
    if (eq(op, "PutLogEvents")) return putEvents(db, a, io, req);
    if (eq(op, "GetLogEvents")) return getEvents(db, a, req);
    if (eq(op, "FilterLogEvents")) return filterEvents(db, a, req, legacy);
    if (eq(op, "PutRetentionPolicy")) return retention(db, a, io, req, false);
    if (eq(op, "DeleteRetentionPolicy")) return retention(db, a, io, req, true);
    if (eq(op, "PutLogGroupDeletionProtection")) return deletionProtection(db, a, req);
    if (eq(op, "AssociateKmsKey")) return kmsKey(db, a, req, false);
    if (eq(op, "DisassociateKmsKey")) return kmsKey(db, a, req, true);
    if (eq(op, "TagLogGroup") or eq(op, "UntagLogGroup") or eq(op, "ListTagsLogGroup") or
        eq(op, "TagResource") or eq(op, "UntagResource") or eq(op, "ListTagsForResource"))
        return handleTagRequest(db, a, op, req);
    return fault(a, "UnknownOperationException", try fmt(a, "Operation {s} is not supported.", .{op}));
}

pub fn handle(db: *Store, a: A, io: c.Io, op: S, r: c.Request, legacy: bool) !Response {
    const req = c.requestObject(a, r.body) catch return fault(a, "SerializationException", "Failed to parse the request body.");
    return resolveOp(db, a, io, op, req, legacy);
}

test "log groups, streams, events and filters stay in the shared store" {
    const t = std.testing;
    var store = Store{ .io = t.io };
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try handle(&store, a, t.io, "CreateLogGroup", .{ .method = .POST, .path = "logs", .query = "", .body = "{\"logGroupName\":\"group\"}" }, false);
    _ = try handle(&store, a, t.io, "CreateLogStream", .{ .method = .POST, .path = "logs", .query = "", .body = "{\"logGroupName\":\"group\",\"logStreamName\":\"stream\"}" }, false);
    const put = try handle(&store, a, t.io, "PutLogEvents", .{ .method = .POST, .path = "logs", .query = "", .body =
        \\{"logGroupName":"group","logStreamName":"stream","logEvents":[{"timestamp":10,"message":"first"},{"timestamp":20,"message":"second"}]}
    }, false);
    _ = try t.expect(put.status.class() == .success);
    const got = try handle(&store, a, t.io, "GetLogEvents", .{ .method = .POST, .path = "logs", .query = "", .body =
        \\{"logGroupName":"group","logStreamName":"stream","startFromHead":true}
    }, false);
    try t.expect(std.mem.find(u8, got.body, "second") != null);
    const filtered = try handle(&store, a, t.io, "FilterLogEvents", .{ .method = .POST, .path = "logs", .query = "", .body =
        \\{"logGroupName":"group","filterPattern":"second"}
    }, false);
    try t.expect(std.mem.find(u8, filtered.body, "second") != null);
    try t.expect(std.mem.find(u8, filtered.body, "first") == null);
}
