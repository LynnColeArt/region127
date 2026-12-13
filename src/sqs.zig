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
const Wire = @import("sqs_wire.zig");
const Message = Wire.Message;
const input = @import("sqs_input.zig");
const Form = input.Form;
const Action = input.Action;
const Queue = input.Queue;
const Attribute = input.Attribute;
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
    notify(db, io);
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

fn receive(db: *Store, a: A, io: Io, form: Form, name: S, queue: Queue) ![]const Message {
    const prefix = try c.join(a, &.{ "msg", name, "" });
    const max = form.integer("MaxNumberOfMessages", 1, 1, 10);
    const visibility = form.integer("VisibilityTimeout", queue.visibility, 0, 43200);
    const deadline = awake(io) + form.integer("WaitTimeSeconds", queue.wait_time, 0, 20) * 1000;
    const queue_key = try c.join(a, &.{ "queue", name });
    const result = try a.alloc(Message, @intCast(max));
    var scratch = std.heap.ArenaAllocator.init(c.heap);
    defer scratch.deinit();
    while (true) {
        const now = awake(io);
        var earliest = deadline;
        var count: usize = 0;
        if (db.get(queue_key) == null) return error.QueueMissing;
        for (try db.keys(scratch.allocator(), prefix)) |key| {
            const visible = try std.fmt.parseInt(i64, db.map.get(key).?.mime, 10);
            if (visible > now) {
                earliest = @min(earliest, visible);
                continue;
            }
            result[count] = try checkout(db, a, io, name, key, visibility);
            count += 1;
            if (count == max) break;
        }
        if (count > 0 or now >= deadline) return result[0..count];
        // Arm against the sequence read under the mutex before releasing it.
        // Sends between unlock and wait change the value and prevent a lost wake.
        _ = scratch.reset(.{ .retain_with_limit = 65536 });
        const sequence = db.queue_epoch.load(.acquire);
        const paused = try db.pause(io);
        defer paused.relock();
        try io.futexWaitTimeout(u32, &db.queue_epoch.raw, sequence, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(earliest - now) } });
    }
}

/// In-process EventBridge delivery uses the same delay and visibility state
/// as the Query API. Missing destination queues are best-effort misses.
pub fn deliver(db: *Store, a: A, io: Io, name: S, body: S) !void {
    const data = db.get(try c.join(a, &.{ "queue", name })) orelse return;
    const queue = try std.json.parseFromSliceLeaky(Queue, a, data, .{});
    _ = try enqueue(db, a, io, name, body, &.{}, queue.delay);
}

fn url(a: A, host: S, name: S) !S {
    return fmt(a, "http://{s}/000000000000/{s}", .{ host, name });
}
fn list(db: *Store, w: Wire, form: Form, host: S) !Response {
    const a = w.a;
    const marker = c.decodeToken(a, form.get("NextToken")) catch return w.fault("InvalidParameterValue", "Invalid NextToken.");
    const max = form.integer("MaxResults", 1000, 1, 1000);
    const prefix = form.get("QueueNamePrefix");
    var names: std.ArrayList(S) = .empty;
    var last: S = "";
    var next: ?S = null;
    for (try db.keys(a, "queue/")) |key| {
        const name = key[6..];
        if (!c.starts(name, prefix) or !std.mem.lessThan(u8, marker, name)) continue;
        if (names.items.len == max) {
            next = try c.base64(a, last);
            break;
        }
        try names.append(a, try url(a, host, name));
        last = name;
    }
    if (w.is_json) return w.json(.{ .QueueUrls = names.items, .NextToken = next });
    var out: Io.Writer.Allocating = .init(a);
    for (names.items) |value| try out.writer.print("<QueueUrl>{s}</QueueUrl>", .{try xml(a, value)});
    if (next) |value| try out.writer.print("<NextToken>{s}</NextToken>", .{value});
    return w.response(out.written());
}
fn notify(db: *Store, io: Io) void {
    _ = db.queue_epoch.fetchAdd(1, .release);
    io.futexWake(u32, &db.queue_epoch.raw, std.math.maxInt(u32));
}
fn noQueue(w: Wire) !Response {
    return w.fault("AWS.SimpleQueueService.NonExistentQueue", "The specified queue does not exist for this wsdl version.");
}
pub fn handle(db: *Store, a: A, io: Io, r: c.Request) !Response {
    var form = Form{ .a = a };
    const target = r.header("x-amz-target");
    const is_json = c.starts(target, "AmazonSQS.");
    var w = Wire{ .a = a, .io = io, .op = "", .is_json = is_json };
    if (is_json) {
        form.readJson(c.suffix(target, '.'), r.body) catch return w.fault("SerializationException", "Invalid JSON request.");
    } else {
        try form.read(r.body);
        try form.read(r.query);
    }
    const op = form.get("Action");
    w.op = op;
    if (op.len == 0) return w.fault("MissingAction", "The request is missing the parameter Action.");
    const action = std.meta.stringToEnum(Action, op) orelse return w.fault("InvalidAction", try fmt(a, "The action {s} is not valid for this web service.", .{op}));
    const host = try r.authority(a, db.port);
    if (action == .ListQueues) return list(db, w, form, host);
    const queue_url = form.get("QueueUrl");
    const name = if (action == .CreateQueue or action == .GetQueueUrl) form.get("QueueName") else c.suffix(if (queue_url.len > 0) queue_url else r.path, '/');
    if ((action == .CreateQueue or action == .GetQueueUrl) and name.len == 0) return w.missing("QueueName");
    if (name.len > 256 or std.mem.findScalar(u8, name, '/') != null) return w.fault("InvalidParameterValue", "Invalid queue name.");
    const key = try c.join(a, &.{ "queue", name });
    var queue = if (db.get(key)) |raw| try std.json.parseFromSliceLeaky(Queue, a, raw, .{ .allocate = .alloc_always }) else if (action == .CreateQueue) Queue{ .created = wall(io) } else return noQueue(w);
    switch (action) {
        .ListQueues => unreachable,
        .CreateQueue, .GetQueueUrl, .SetQueueAttributes => {
            if (action != .GetQueueUrl) {
                try form.configure(&queue);
                queue.modified = wall(io);
                try db.save(key, try c.encode(a, queue));
                if (action == .SetQueueAttributes) return w.empty();
            }
            const value = try url(a, host, name);
            if (is_json) return w.json(.{ .QueueUrl = value });
            return w.response(try fmt(a, "<QueueUrl>{s}</QueueUrl>", .{try xml(a, value)}));
        },
        .GetQueueAttributes => return @import("sqs_attributes.zig").get(db, w, form, name, queue),
        .SendMessage => {
            const body = form.get("MessageBody");
            if (body.len == 0) return w.missing("MessageBody");
            if (!@import("s3_xml.zig").validText(body)) return w.fault("InvalidMessageContents", "Message body is not valid XML text.");
            const msg = try enqueue(db, a, io, name, body, try form.attributes(), form.integer("DelaySeconds", queue.delay, 0, 900));
            return w.sent(msg);
        },
        .ReceiveMessage => {
            const messages = receive(db, a, io, form, name, queue) catch |err| switch (err) {
                error.QueueMissing => return noQueue(w),
                else => return err,
            };
            return w.received(form, messages);
        },
        .DeleteMessage, .ChangeMessageVisibility => {
            const receipt = form.get("ReceiptHandle");
            if (receipt.len == 0) return w.missing("ReceiptHandle");
            const receipt_key = try receiptKey(a, name, receipt);
            if (db.get(receipt_key)) |id| {
                if (action == .DeleteMessage) {
                    try db.remove(id);
                    try db.remove(receipt_key);
                } else {
                    const visibility = form.integer("VisibilityTimeout", -1, 0, 43200);
                    if (visibility < 0) return w.missing("VisibilityTimeout");
                    const bytes = db.get(id) orelse return w.fault("MessageNotInflight", "Message is no longer in flight.");
                    try db.put(id, bytes, try c.encode(a, awake(io) + visibility * 1000));
                    notify(db, io);
                }
            } else if (action == .ChangeMessageVisibility) return w.fault("ReceiptHandleIsInvalid", "Invalid receipt handle.");
            return w.empty();
        },
        .DeleteQueue, .PurgeQueue => {
            try c.removePrefix(db, a, try c.join(a, &.{ "msg", name, "" }));
            try c.removePrefix(db, a, try c.join(a, &.{ "receipt", name, "" }));
            if (action == .DeleteQueue) try db.remove(key);
            notify(db, io);
            return w.empty();
        },
    }
}
