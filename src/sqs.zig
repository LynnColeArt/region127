const std = @import("std");
const c = @import("core.zig");
const Io = c.Io;
const A = c.A;
const S = c.S;
const fmt = c.fmt;
const Response = c.Response;
const Store = c.Store;
const eq = c.eq;
const join = c.join;
const param = c.param;
const xml = c.xml;
const failure = c.failure;
const next = c.next;
const suffix = c.suffix;

pub fn handle(db: *Store, a: A, io: Io, path: S, q: S) !Response {
    const op = try param(a, q, "Action");
    const url = try param(a, q, "QueueUrl");
    const n = if (eq(op, "CreateQueue") or eq(op, "GetQueueUrl")) try param(a, q, "QueueName") else suffix(if (url.len > 0) url else path, '/');
    if (n.len == 0 or n.len > 80 or std.mem.findScalar(u8, n, '/') != null) return error.Invalid;
    const k = try join(a, &.{ "queue", n });
    const prefix = try join(a, &.{ "msg", n, "" });
    var result: S = "";
    if (eq(op, "CreateQueue")) try db.save(k, "");
    if (db.get(k) == null) return failure(a, .bad_request, "AWS.SimpleQueueService.NonExistentQueue");
    if (eq(op, "CreateQueue") or eq(op, "GetQueueUrl")) {
        result = try fmt(a, "<QueueUrl>http://127.0.0.1:{d}/sqs/123456789012/{s}</QueueUrl>", .{ db.port, try xml(a, n) });
    } else if (eq(op, "SendMessage")) {
        const body = try param(a, q, "MessageBody");
        if (body.len == 0) return error.Invalid;
        const id = try next(db, a);
        var digest: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(body, &digest, .{});
        try db.save(try std.mem.concat(a, u8, &.{ prefix, id }), body);
        result = try fmt(a, "<MessageId>{s}</MessageId><MD5OfMessageBody>{s}</MD5OfMessageBody>", .{ id, std.fmt.bytesToHex(digest, .lower) });
    } else if (eq(op, "ReceiveMessage") or eq(op, "GetQueueAttributes")) {
        const now = Io.Timestamp.now(io, .awake).toSeconds();
        const timeout = std.fmt.parseInt(u16, try param(a, q, "VisibilityTimeout"), 10) catch 30;
        var count: usize = 0;
        for (try db.keys(a, prefix)) |key| {
            const receipt = try join(a, &.{ "receipt", key });
            if (db.get(receipt)) |ts| if (try std.fmt.parseInt(i64, ts, 10) > now) continue;
            count += 1;
            if (eq(op, "ReceiveMessage")) {
                const id = key[prefix.len..];
                result = try fmt(a, "<Message><MessageId>{s}</MessageId><ReceiptHandle>{s}</ReceiptHandle><Body>{s}</Body></Message>", .{ id, id, try xml(a, db.get(key).?) });
                try db.save(receipt, try fmt(a, "{d}", .{now + timeout}));
                break;
            }
        }
        if (eq(op, "GetQueueAttributes")) result = try fmt(a, "<Attribute><Name>ApproximateNumberOfMessages</Name><Value>{d}</Value></Attribute>", .{count});
    } else if (eq(op, "DeleteMessage")) {
        const id = try param(a, q, "ReceiptHandle");
        const key = try std.mem.concat(a, u8, &.{ prefix, id });
        const receipt = try join(a, &.{ "receipt", key });
        if (db.get(receipt) == null) return failure(a, .bad_request, "ReceiptHandleIsInvalid");
        try db.remove(receipt);
        try db.remove(key);
    } else return error.Invalid;
    return .{ .body = try fmt(a, "<{s}Response><{s}Result>{s}</{s}Result></{s}Response>", .{ op, op, result, op, op }) };
}
