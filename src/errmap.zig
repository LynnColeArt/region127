//! Standalone error catalog for embedded request handlers. The Go executable
//! also has service-specific renderers, so its HTTP contract stays separate.
const std = @import("std");
const c = @import("core.zig");
const S = c.S;
const A = c.A;

pub const Family = enum { s3, ddb, sqs };
pub const Wire = struct {
    status: u10,
    message: S,
    wire: ?S = null,
    kind: enum { Sender, Receiver } = .Sender,
};
pub const Definition = struct {
    code: S,
    s3: ?Wire = null,
    ddb: ?Wire = null,
    sqs: ?Wire = null,

    pub fn forFamily(self: Definition, family: Family) ?Wire {
        return switch (family) {
            .s3 => self.s3,
            .ddb => self.ddb,
            .sqs => self.sqs,
        };
    }
};

pub const catalog: []const Definition = @import("error_catalog.zon");
pub const Fault = struct {
    code: S,
    message: S = "",
    status: ?std.http.Status = null,
    /// S3 error context in protocol order. An empty value differs from an absent key.
    context: struct {
        Key: ?S = null,
        BucketName: ?S = null,
        UploadId: ?S = null,
        PartNumber: ?S = null,
        VersionId: ?S = null,
        Resource: ?S = null,
        Condition: ?S = null,
    } = .{},
    /// DynamoDB extra JSON members such as CancellationReasons, with or without braces.
    extra: S = "",
};
pub const Identifiers = struct { request: S, host: S = "" };

pub fn lookup(code: S) ?*const Definition {
    var lo: usize = 0;
    var hi = catalog.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, code, catalog[mid].code)) {
            .eq => return &catalog[mid],
            .lt => hi = mid,
            .gt => lo = mid + 1,
        }
    }
    return null;
}

pub fn status(family: Family, code: S) std.http.Status {
    const def = lookup(code) orelse return .internal_server_error;
    const row = def.forFamily(family) orelse return .internal_server_error;
    return @enumFromInt(row.status);
}

fn resolve(a: A, family: Family, fault: Fault) !Wire {
    const def = lookup(fault.code);
    if (def) |d| if (d.forFamily(family)) |entry| {
        var row = entry;
        if (row.wire == null) row.wire = d.code;
        if (fault.status) |s| row.status = @intFromEnum(s);
        if (fault.message.len != 0) row.message = fault.message;
        return row;
    };
    // Unknown failures must not leak internal details. A pinned status
    // explicitly opts into a custom error shape.
    const fallback = lookup("InternalError").?.forFamily(family).?;
    const pinned = fault.status orelse {
        var row = fallback;
        if (row.wire == null) row.wire = "InternalError";
        return row;
    };
    const code = if (family == .ddb and std.mem.findScalar(u8, fault.code, '#') == null)
        try c.fmt(a, "com.amazonaws.dynamodb.v20120810#{s}", .{fault.code})
    else
        try a.dupe(u8, fault.code);
    return .{
        .wire = code,
        .status = @intFromEnum(pinned),
        .message = if (fault.message.len > 0) fault.message else fallback.message,
        .kind = if (@intFromEnum(pinned) >= 500) .Receiver else .Sender,
    };
}

fn extraMembers(a: A, raw: S) !S {
    const rest = std.mem.trim(u8, raw, " \t\r\n");
    if (rest.len == 0) return "";
    const obj = try c.parse(a, if (rest[0] == '{') rest else try c.fmt(a, "{{{s}}}", .{rest}));
    if (obj != .object or obj.object.contains("__type") or obj.object.contains("message")) return error.InvalidErrorDetails;
    if (obj.object.count() == 0) return "";
    const encoded = try c.encode(a, obj);
    return encoded[1 .. encoded.len - 1];
}

/// Allocate in a request arena. All response bytes are static or owned by
/// that arena, including any custom error shape and request IDs.
pub fn render(a: A, family: Family, fault: Fault, ids: Identifiers) !c.Response {
    const row = try resolve(a, family, fault);
    if (row.status < 100 or row.status > 599) return error.InvalidStatus;
    const name = row.wire.?;
    for ([_]S{ name, row.message, ids.request, ids.host }) |text| {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    }
    var result = c.Response{ .status = @enumFromInt(row.status) };
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    switch (family) {
        .s3 => {
            try result.add(a, "X-Amz-Request-Id", try a.dupe(u8, ids.request));
            try result.add(a, "X-Amz-Id-2", try a.dupe(u8, ids.host));
            try w.print("<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>{s}</Code><Message>{s}</Message>", .{ try c.xml(a, name), try c.xml(a, row.message) });
            inline for (std.meta.fields(@TypeOf(fault.context))) |field| {
                if (@field(fault.context, field.name)) |value| {
                    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
                    try w.print("<" ++ field.name ++ ">{s}</" ++ field.name ++ ">", .{try c.xml(a, value)});
                }
            }
            try w.print("<RequestId>{s}</RequestId><HostId>{s}</HostId></Error>", .{ try c.xml(a, ids.request), try c.xml(a, ids.host) });
        },
        .sqs => {
            result.mime = "text/xml";
            try w.print("<?xml version=\"1.0\"?><ErrorResponse xmlns=\"http://queue.amazonaws.com/doc/2012-11-05/\"><Error><Type>{s}</Type><Code>{s}</Code><Message>{s}</Message><Detail/></Error><RequestId>{s}</RequestId></ErrorResponse>", .{
                @tagName(row.kind), try c.xml(a, name), try c.xml(a, row.message), try c.xml(a, ids.request),
            });
        },
        .ddb => {
            result.mime = "application/x-amz-json-1.0";
            try result.add(a, "X-Amzn-Errortype", name);
            try result.add(a, "X-Amzn-Requestid", try a.dupe(u8, ids.request));
            try w.print("{{\"__type\":{s}", .{try c.encode(a, name)});
            if (row.message.len > 0) try w.print(",\"message\":{s}", .{try c.encode(a, row.message)});
            const extra = try extraMembers(a, fault.extra);
            if (extra.len != 0) try w.print(",{s}", .{extra});
            try w.writeByte('}');
        },
    }
    result.body = out.written();
    return result;
}

test "canonical codes are sorted and status lookups respect protocol boundaries" {
    const t = std.testing;
    var totals = [_]usize{0} ** 3;
    for (catalog, 0..) |entry, i| {
        if (i > 0) try t.expect(std.mem.lessThan(u8, catalog[i - 1].code, entry.code));
        try t.expectEqual(&catalog[i], lookup(entry.code).?);
        for ([_]Family{ .s3, .ddb, .sqs }, 0..) |family, j| {
            if (entry.forFamily(family)) |w| {
                totals[j] += 1;
                try t.expectEqual(w.status, @intFromEnum(status(family, entry.code)));
            } else try t.expectEqual(.internal_server_error, status(family, entry.code));
        }
    }
    try t.expectEqual([_]usize{ 56, 31, 29 }, totals);
    try t.expectEqual(.internal_server_error, status(.sqs, "Unknown"));
}

test "embedded errors escape text, retain aliases and suppress unknown messages" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ids: Identifiers = .{ .request = "sample", .host = "two" };
    const s3 = try render(a, .s3, .{ .code = "NoSuchKey", .context = .{ .Key = "<test&>" } }, ids);
    try t.expectEqual(.not_found, s3.status);
    try t.expect(std.mem.find(u8, s3.body, "<Key>&lt;test&amp;&gt;</Key>") != null);
    const sqs = try render(a, .sqs, .{ .code = "QueueDoesNotExist" }, ids);
    try t.expect(std.mem.find(u8, sqs.body, "<Code>AWS.SimpleQueueService.NonExistentQueue</Code>") != null);
    const unknown = try render(a, .sqs, .{ .code = "Accident", .message = "internal details" }, ids);
    try t.expectEqual(.internal_server_error, unknown.status);
    try t.expect(std.mem.find(u8, unknown.body, "internal details") == null);
    const ddb = try render(a, .ddb, .{ .code = "SerializationException", .extra = "\"test\":123" }, ids);
    try t.expectEqualStrings("{\"__type\":\"com.amazon.coral.service#SerializationException\",\"test\":123}", ddb.body);
    try t.expectError(error.InvalidErrorDetails, render(a, .ddb, .{ .code = "AccessDenied", .extra = "{\"__type\":\"override\"}" }, ids));
    try t.expectError(error.InvalidUtf8, render(a, .ddb, .{ .code = "AccessDenied", .message = "\xff" }, ids));
    try t.expectError(error.InvalidHeader, render(a, .s3, .{ .code = "AccessDenied" }, .{ .request = "bad\nheader" }));
    try t.expectError(error.InvalidHeader, render(a, .ddb, .{ .code = "Bad\rCode", .status = .bad_request }, ids));
}

fn checkGoCase(a: A, line: S) !void {
    const t = std.testing;
    const expected = try c.parse(a, line);
    const family = std.meta.stringToEnum(Family, try c.str(expected, "family")) orelse return error.InvalidProtocol;
    var fault = Fault{ .code = try c.str(expected, "code") };
    if (c.boolean(expected, "custom")) {
        fault.status = .bad_gateway;
        fault.message = "operand <A&B> \"test\"\nnext";
        fault.extra = "{\"CancellationReasons\":[{\"Code\":\"None\"}]}";
        fault.context = .{ .Condition = "Match", .BucketName = "bucket", .Key = "x&y" };
    }
    const got = try render(a, family, fault, .{ .request = "request", .host = "host" });
    try t.expectEqual(try c.number(expected, "status", 100, 599), @intFromEnum(got.status));
    try t.expectEqualStrings(try c.str(expected, "body"), got.body);
    const headers = try c.field(expected, "headers");
    try t.expectEqual(headers.object.count(), got.headers.items.len + 1);
    for (0..headers.object.count()) |i| {
        const key = headers.object.keys()[i];
        const values = try c.array(headers, key);
        try t.expectEqual(1, values.len);
        const actual = if (c.eq(key, "Content-Type")) got.mime else blk: {
            for (got.headers.items) |h| if (std.ascii.eqlIgnoreCase(h.name, key)) break :blk h.value;
            return error.MissingHeader;
        };
        try t.expectEqualStrings(values[0].string, actual);
    }
}

test "render every error family against a fresh Go archive when supplied" {
    const t = std.testing;
    const path = t.environ.getPosix("REGION127_ERROR_CASES") orelse return error.SkipZigTest;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, path, t.allocator, .limited(2 * 1024 * 1024));
    defer t.allocator.free(bytes);
    var it = std.mem.tokenizeScalar(u8, bytes, '\n');
    var count: usize = 0;
    while (it.next()) |line| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        try checkGoCase(arena.allocator(), line);
        count += 1;
    }
    try t.expectEqual((catalog.len + 2) * 3 * 2, count);
}
