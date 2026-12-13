const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const Io = c.Io;
const Response = c.Response;
const eq = c.eq;
const fmt = c.fmt;
const xml = c.xml;
const Md5 = std.crypto.hash.Md5;
const namespace = "http://queue.amazonaws.com/doc/2012-11-05/";
const input = @import("sqs_input.zig");
const Form = input.Form;
const Attribute = input.Attribute;
const Filter = input.Filter;
pub const Message = struct {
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
fn render(a: A, w: *Io.Writer, msg: Message, system: Filter, filter: Filter) !void {
    try w.print("<Message><MessageId>{s}</MessageId><ReceiptHandle>{s}</ReceiptHandle><MD5OfBody>{s}</MD5OfBody><Body>{s}</Body>", .{ msg.id, msg.receipt, msg.md5, try xml(a, msg.body) });
    const props = try properties(a, msg);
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

fn properties(a: A, msg: Message) ![4]struct { S, S } {
    return .{
        .{ "ApproximateFirstReceiveTimestamp", try c.encode(a, msg.first) },
        .{ "ApproximateReceiveCount", try c.encode(a, msg.count) },
        .{ "SenderId", "AIDAIT2YO5URIRW7OHVHIG" },
        .{ "SentTimestamp", try c.encode(a, msg.sent) },
    };
}

const Wire = @This();
a: A,
io: Io,
op: S,
is_json: bool,

pub fn json(self: Wire, obj: anytype) !Response {
    var res = try c.toJson(self.a, obj);
    try res.add(self.a, "x-amzn-requestid", try c.uuid(self.a, self.io));
    return res;
}
pub fn fault(self: Wire, code: S, reason: S) !Response {
    const a = self.a;
    if (self.is_json) {
        const kind = if (eq(code, "AWS.SimpleQueueService.NonExistentQueue")) "QueueDoesNotExist" else code;
        var res = try self.json(.{ .__type = kind, .message = reason });
        res.status = .bad_request;
        try res.add(a, "x-amzn-errortype", kind);
        return res;
    }
    return .{ .status = .bad_request, .mime = "text/xml", .body = try fmt(a, "<ErrorResponse xmlns=\"" ++ namespace ++ "\"><Error><Type>Sender</Type><Code>{s}</Code><Message>{s}</Message><Detail/></Error><ResponseMetadata><RequestId>{s}</RequestId></ResponseMetadata></ErrorResponse>", .{ code, try xml(a, reason), try c.uuid(a, self.io) }) };
}
pub fn missing(self: Wire, comptime name: S) !Response {
    return self.fault("MissingParameter", "The request must contain the parameter " ++ name ++ ".");
}
pub fn response(self: Wire, result: S) !Response {
    const op = self.op;
    const inner = if (result.len == 0 and (eq(op, "DeleteMessage") or eq(op, "PurgeQueue") or eq(op, "DeleteQueue") or eq(op, "SetQueueAttributes") or eq(op, "ChangeMessageVisibility"))) "" else try fmt(self.a, "<{s}Result>{s}</{s}Result>", .{ op, result, op });
    return .{ .mime = "text/xml", .body = try fmt(self.a, "<?xml version=\"1.0\"?><{s}Response xmlns=\"" ++ namespace ++ "\">{s}<ResponseMetadata><RequestId>{s}</RequestId></ResponseMetadata></{s}Response>", .{ op, inner, try c.uuid(self.a, self.io), op }) };
}
pub fn empty(self: Wire) !Response {
    return if (self.is_json) self.json(c.object()) else self.response("");
}
pub fn sent(self: Wire, msg: Message) !Response {
    const sum = try digest(self.a, msg.attrs, .empty);
    if (self.is_json) return self.json(.{ .MD5OfMessageBody = msg.md5, .MD5OfMessageAttributes = sum, .MessageId = msg.id });
    const attrs = if (sum) |value| try fmt(self.a, "<MD5OfMessageAttributes>{s}</MD5OfMessageAttributes>", .{value}) else "";
    return self.response(try fmt(self.a, "<MD5OfMessageBody>{s}</MD5OfMessageBody>{s}<MessageId>{s}</MessageId>", .{ msg.md5, attrs, msg.id }));
}
pub fn received(self: Wire, form: Form, msgs: []const Message) !Response {
    const a = self.a;
    const system = try form.filter("AttributeName");
    const filter = try form.filter("MessageAttributeName");
    if (!self.is_json) {
        var out: Io.Writer.Allocating = .init(a);
        for (msgs) |msg| try render(a, &out.writer, msg, system, filter);
        return self.response(out.written());
    }
    const values = try a.alloc(c.V, msgs.len);
    for (msgs, values) |msg, *v| {
        v.* = try c.from(a, .{ .MessageId = msg.id, .ReceiptHandle = msg.receipt, .MD5OfBody = msg.md5, .Body = msg.body });
        var attrs = c.object();
        for (try properties(a, msg)) |pair| if (allowed(system, pair[0])) {
            try attrs.object.put(a, pair[0], c.string(pair[1]));
        };
        try v.object.put(a, "Attributes", attrs);
        if (try digest(a, msg.attrs, filter)) |sum| {
            var user = c.object();
            for (msg.attrs) |attr| {
                if (!allowed(filter, attr.name)) continue;
                var data = c.object();
                try data.object.put(a, "DataType", c.string(attr.kind));
                try data.object.put(a, if (eq(attr.transport(), "Binary")) "BinaryValue" else "StringValue", c.string(attr.value));
                try user.object.put(a, attr.name, data);
            }
            try v.object.put(a, "MD5OfMessageAttributes", c.string(sum));
            try v.object.put(a, "MessageAttributes", user);
        }
    }
    return self.json(.{ .Messages = values });
}
