//! SQS Query API. Visibility and delay use monotonic time. Long polling
//! wakes on sends or the earliest deadline, without holding the store lock.
const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const Io = c.Io;
const Store = c.Store;
const Response = c.Response;
const eq = c.eq;
const fmt = c.fmt;
const xml = c.xml;
const Md5 = std.crypto.hash.Md5;
const namespace = "http://queue.amazonaws.com/doc/2012-11-05/";
const Action = enum { CreateQueue, GetQueueUrl, GetQueueAttributes, SendMessage, ReceiveMessage, DeleteMessage };
const Queue = struct { visibility: i64 = 30, delay: i64 = 0 };
const Attribute = struct {
    name: S,
    kind: S,
    value: S,
    fn transport(self: Attribute) S {
        var parts = std.mem.splitScalar(u8, self.kind, '.');
        return parts.first();
    }
    fn less(_: void, x: Attribute, y: Attribute) bool {
        return std.mem.lessThan(u8, x.name, y.name);
    }
};
const Message = struct {
    id: S,
    body: S,
    md5: S,
    attrs: []const Attribute,
    sent: i64,
    first: i64 = 0,
    count: u64 = 0,
    generation: u64 = 0,
    receipt: S = "",
};
const Form = struct {
    a: A,
    values: std.StringHashMapUnmanaged(S) = .empty,
    fn read(self: *Form, raw: S) !void {
        var parts = std.mem.splitScalar(u8, raw, '&');
        while (parts.next()) |part| {
            if (part.len == 0) continue;
            var pair = std.mem.splitScalar(u8, part, '=');
            const name = try c.decode(self.a, pair.first(), true);
            const value = try c.decode(self.a, pair.rest(), true);
            if (!std.unicode.utf8ValidateSlice(name) or !std.unicode.utf8ValidateSlice(value)) return error.Invalid;
            if (self.values.count() >= 8192) return error.Invalid;
            const entry = try self.values.getOrPut(self.a, name);
            if (!entry.found_existing) entry.value_ptr.* = value;
        }
    }
    fn get(self: Form, name: S) S {
        return self.values.get(name) orelse "";
    }
    fn integer(self: Form, name: S, default: i64, min: i64, max: i64) i64 {
        const raw = self.values.get(name) orelse return default;
        return std.math.clamp(std.fmt.parseInt(i64, raw, 10) catch 0, min, max);
    }
    fn configure(self: Form, queue: *Queue) !void {
        for (1..self.values.count() + 1) |i| {
            const name = self.get(try fmt(self.a, "Attribute.{d}.Name", .{i}));
            if (name.len == 0) break;
            const value = self.get(try fmt(self.a, "Attribute.{d}.Value", .{i}));
            const n = std.fmt.parseInt(i64, value, 10) catch continue;
            if (eq(name, "VisibilityTimeout")) queue.visibility = std.math.clamp(n, 0, 43200);
            if (eq(name, "DelaySeconds")) queue.delay = std.math.clamp(n, 0, 900);
        }
    }
    fn filter(self: Form, prefix: S) !Filter {
        var set: Filter = .empty;
        for (1..self.values.count() + 1) |i| {
            const name = self.get(try fmt(self.a, "{s}.{d}", .{ prefix, i }));
            if (name.len == 0) break;
            if (eq(name, "All")) return .empty;
            try set.put(self.a, name, {});
        }
        return set;
    }
    fn attributes(self: Form) ![]Attribute {
        var items: std.StringHashMapUnmanaged(Attribute) = .empty;
        var it = self.values.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            if (!c.starts(key, "MessageAttribute.") or !std.mem.endsWith(u8, key, ".Name")) continue;
            const name = e.value_ptr.*;
            if (name.len == 0) continue;
            const base = key[0 .. key.len - ".Name".len];
            const kind = self.values.get(try fmt(self.a, "{s}.Value.DataType", .{base})) orelse "String";
            const binary = eq(kind, "Binary") or c.starts(kind, "Binary.");
            var value = self.get(try fmt(self.a, "{s}.Value.{s}Value", .{ base, if (binary) "Binary" else "String" }));
            if (binary) {
                const decoded = c.unbase64(self.a, value) catch "";
                value = try c.base64(self.a, decoded);
            }
            try items.put(self.a, name, .{ .name = name, .kind = kind, .value = value });
        }
        const result = try self.a.alloc(Attribute, items.count());
        var vals = items.valueIterator();
        for (result) |*attr| attr.* = vals.next().?.*;
        std.mem.sort(Attribute, result, {}, Attribute.less);
        return result;
    }
};
const Filter = std.StringHashMapUnmanaged(void);
fn allowed(filter: Filter, name: S) bool {
    return filter.count() == 0 or filter.contains(name);
}
fn digestField(hash: *Md5, field: S) void {
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(field.len), .big);
    hash.update(&length);
    hash.update(field);
}
fn digest(a: A, attrs: []const Attribute, filter: Filter) !?S {
    var hash = Md5.init(.{});
    var used = false;
    for (attrs) |attr| {
        if (!allowed(filter, attr.name)) continue;
        used = true;
        const label = attr.transport();
        digestField(&hash, attr.name);
        digestField(&hash, label);
        digestField(&hash, if (eq(label, "Binary")) try c.unbase64(a, attr.value) else attr.value);
    }
    if (!used) return null;
    var raw: [16]u8 = undefined;
    hash.final(&raw);
    return try a.dupe(u8, &std.fmt.bytesToHex(raw, .lower));
}
fn wall(io: Io) i64 {
    return Io.Timestamp.now(io, .real).toMilliseconds();
}
fn awake(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}
fn receiptKey(a: A, name: S, handle_id: S) !S {
    return c.join(a, &.{ "receipt", name, handle_id });
}

pub fn enqueue(db: *Store, a: A, io: Io, name: S, body: S, attrs: []const Attribute, delay: i64) !Message {
    var raw: [16]u8 = undefined;
    Md5.hash(body, &raw, .{});
    const msg = Message{ .id = try c.uuid(a, io), .body = body, .attrs = attrs, .sent = wall(io), .md5 = try a.dupe(u8, &std.fmt.bytesToHex(raw, .lower)), .generation = @intFromBool(delay > 0) };
    const k = try c.join(a, &.{ "msg", name, try c.next(db, a) });
    try db.put(k, try c.encode(a, msg), try c.encode(a, awake(io) + delay * 1000));
    _ = db.queue_epoch.fetchAdd(1, .release);
    io.futexWake(u32, &db.queue_epoch.raw, std.math.maxInt(u32));
    return msg;
}

fn checkout(db: *Store, a: A, io: Io, name: S, k: S, visibility: i64) !Message {
    var msg = try std.json.parseFromSliceLeaky(Message, a, db.get(k).?, .{ .allocate = .alloc_always });
    if (msg.receipt.len > 0) try db.remove(try receiptKey(a, name, msg.receipt));
    msg.count = try std.math.add(u64, msg.count, 1);
    msg.generation = try std.math.add(u64, msg.generation, 1);
    if (msg.first == 0) msg.first = wall(io);
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const token = try c.encode(a, .{ .v = 1, .q = name, .m = msg.id, .g = msg.generation, .e = wall(io) + visibility * 1000, .n = try c.base64(a, &nonce) });
    msg.receipt = std.mem.trimEnd(u8, try c.base64(a, token), "=");
    try db.put(k, try c.encode(a, msg), try c.encode(a, awake(io) + visibility * 1000));
    try db.save(try receiptKey(a, name, msg.receipt), k);
    return msg;
}

fn render(a: A, w: *Io.Writer, msg: Message, system: Filter, filter: Filter) !void {
    try w.print("<Message><MessageId>{s}</MessageId><ReceiptHandle>{s}</ReceiptHandle><MD5OfBody>{s}</MD5OfBody><Body>{s}</Body>", .{ msg.id, msg.receipt, msg.md5, try xml(a, msg.body) });
    const props = [_]struct { S, S }{
        .{ "ApproximateFirstReceiveTimestamp", try c.encode(a, msg.first) },
        .{ "ApproximateReceiveCount", try c.encode(a, msg.count) },
        .{ "SenderId", "AIDAIT2YO5URIRW7OHVHIG" },
        .{ "SentTimestamp", try c.encode(a, msg.sent) },
    };
    for (props) |pair| if (allowed(system, pair[0])) {
        try w.print("<Attribute><Name>{s}</Name><Value>{s}</Value></Attribute>", .{ pair[0], pair[1] });
    };
    if (try digest(a, msg.attrs, filter)) |md5| {
        try w.print("<MD5OfMessageAttributes>{s}</MD5OfMessageAttributes>", .{md5});
        for (msg.attrs) |attr| {
            if (!allowed(filter, attr.name)) continue;
            const tag = if (eq(attr.transport(), "Binary")) "BinaryValue" else "StringValue";
            try w.print("<MessageAttribute><Name>{s}</Name><Value><{s}>{s}</{s}><DataType>{s}</DataType></Value></MessageAttribute>", .{ try xml(a, attr.name), tag, try xml(a, attr.value), tag, try xml(a, attr.kind) });
        }
    }
    try w.writeAll("</Message>");
}

fn receive(db: *Store, a: A, io: Io, form: Form, name: S, queue: Queue) !S {
    const prefix = try c.join(a, &.{ "msg", name, "" });
    const max = form.integer("MaxNumberOfMessages", 1, 1, 10);
    const visibility = form.integer("VisibilityTimeout", queue.visibility, 0, 43200);
    const deadline = awake(io) + form.integer("WaitTimeSeconds", 0, 0, 20) * 1000;
    const system = try form.filter("AttributeName");
    const filter = try form.filter("MessageAttributeName");
    var scratch = std.heap.ArenaAllocator.init(c.heap);
    defer scratch.deinit();
    while (true) {
        const now = awake(io);
        var earliest = deadline;
        var count: usize = 0;
        var result: Io.Writer.Allocating = .init(a);
        for (try db.keys(scratch.allocator(), prefix)) |key| {
            const visible = try std.fmt.parseInt(i64, db.map.get(key).?.mime, 10);
            if (visible > now) {
                earliest = @min(earliest, visible);
                continue;
            }
            const msg = try checkout(db, a, io, name, key, visibility);
            try render(a, &result.writer, msg, system, filter);
            count += 1;
            if (count == max) break;
        }
        if (count > 0 or now >= deadline) return result.written();
        // Arm against the sequence read under the mutex before releasing it.
        // Sends between unlock and wait change the value and prevent a lost wake.
        _ = scratch.reset(.{ .retain_with_limit = 65536 });
        const sequence = db.queue_epoch.load(.acquire);
        const paused = try db.pause(io);
        defer paused.relock();
        try io.futexWaitTimeout(u32, &db.queue_epoch.raw, sequence, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(earliest - now) } });
    }
}

fn fault(a: A, io: Io, code: S, reason: S) !Response {
    return .{ .status = .bad_request, .mime = "text/xml", .body = try fmt(a, "<ErrorResponse xmlns=\"" ++ namespace ++ "\"><Error><Type>Sender</Type><Code>{s}</Code><Message>{s}</Message><Detail/></Error><ResponseMetadata><RequestId>{s}</RequestId></ResponseMetadata></ErrorResponse>", .{ code, try xml(a, reason), try c.uuid(a, io) }) };
}
fn missing(a: A, io: Io, comptime name: S) !Response {
    return fault(a, io, "MissingParameter", "The request must contain the parameter " ++ name ++ ".");
}
fn response(a: A, io: Io, op: S, result: S) !Response {
    const inner = if (eq(op, "DeleteMessage")) "" else try fmt(a, "<{s}Result>{s}</{s}Result>", .{ op, result, op });
    return .{ .mime = "text/xml", .body = try fmt(a, "<?xml version=\"1.0\"?><{s}Response xmlns=\"" ++ namespace ++ "\">{s}<ResponseMetadata><RequestId>{s}</RequestId></ResponseMetadata></{s}Response>", .{ op, inner, try c.uuid(a, io), op }) };
}
pub fn handle(db: *Store, a: A, io: Io, r: c.Request) !Response {
    var form = Form{ .a = a };
    try form.read(r.body);
    try form.read(r.query);
    const op = form.get("Action");
    if (op.len == 0) return fault(a, io, "MissingAction", "The request is missing the parameter Action.");
    const action = std.meta.stringToEnum(Action, op) orelse return fault(a, io, "InvalidAction", try fmt(a, "The action {s} is not valid for this web service.", .{op}));
    const url = form.get("QueueUrl");
    const name = if (action == .CreateQueue or action == .GetQueueUrl) form.get("QueueName") else c.suffix(if (url.len > 0) url else r.path, '/');
    if (action == .CreateQueue and name.len == 0) return missing(a, io, "QueueName");
    if (name.len > 256 or std.mem.findScalar(u8, name, '/') != null) return fault(a, io, "InvalidParameterValue", "Invalid queue name.");
    const k = try c.join(a, &.{ "queue", name });
    var queue = if (db.get(k)) |data| try std.json.parseFromSliceLeaky(Queue, a, data, .{}) else if (action == .CreateQueue) Queue{} else return fault(a, io, "AWS.SimpleQueueService.NonExistentQueue", "The specified queue does not exist for this wsdl version.");
    switch (action) {
        .CreateQueue, .GetQueueUrl => {
            if (action == .CreateQueue) {
                try form.configure(&queue);
                try db.save(k, try c.encode(a, queue));
            }
            const host = r.header("host");
            return response(a, io, op, try fmt(a, "<QueueUrl>http://{s}/000000000000/{s}</QueueUrl>", .{ try xml(a, host), try xml(a, name) }));
        },
        .SendMessage => {
            const body = form.get("MessageBody");
            if (body.len == 0) return missing(a, io, "MessageBody");
            const msg = try enqueue(db, a, io, name, body, try form.attributes(), form.integer("DelaySeconds", queue.delay, 0, 900));
            const attrs = if (try digest(a, msg.attrs, .empty)) |sum| try fmt(a, "<MD5OfMessageAttributes>{s}</MD5OfMessageAttributes>", .{sum}) else "";
            return response(a, io, op, try fmt(a, "<MD5OfMessageBody>{s}</MD5OfMessageBody>{s}<MessageId>{s}</MessageId>", .{ msg.md5, attrs, msg.id }));
        },
        .ReceiveMessage => return response(a, io, op, try receive(db, a, io, form, name, queue)),
        .DeleteMessage => {
            const receipt = form.get("ReceiptHandle");
            if (receipt.len == 0) return missing(a, io, "ReceiptHandle");
            const key = try receiptKey(a, name, receipt);
            if (db.get(key)) |id| {
                try db.remove(id);
                try db.remove(key);
            }
            return response(a, io, op, "");
        },
        .GetQueueAttributes => {
            var count: usize = 0;
            const now = awake(io);
            for (try db.keys(a, try c.join(a, &.{ "msg", name, "" }))) |key| {
                if (try std.fmt.parseInt(i64, db.map.get(key).?.mime, 10) <= now) count += 1;
            }
            return response(a, io, op, try fmt(a, "<Attribute><Name>ApproximateNumberOfMessages</Name><Value>{d}</Value></Attribute>", .{count}));
        },
    }
}

/// In-process EventBridge delivery uses the same delay and visibility state
/// as the Query API. Missing destination queues are best-effort misses.
pub fn deliver(db: *Store, a: A, io: Io, name: S, body: S) !void {
    const data = db.get(try c.join(a, &.{ "queue", name })) orelse return;
    const queue = try std.json.parseFromSliceLeaky(Queue, a, data, .{});
    _ = try enqueue(db, a, io, name, body, &.{}, queue.delay);
}
