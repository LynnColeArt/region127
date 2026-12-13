//! Library-only SNS fan-out and EventBridge target dispatch. A caller
//! supplies the authorized destinations and any HTTP client explicitly.
//! No subscription or outbound HTTP endpoint is mounted by the server.
const std = @import("std");
const c = @import("core.zig");
const Emulator = @import("root.zig").Emulator;
const input = @import("sqs_input.zig");
const dates = @import("dates.zig");
const A = c.A;
const S = c.S;
const eq = c.eq;
pub const Policy = @import("sns_filter.zig");
/// Binary attribute values use the same base64 representation as SQS JSON.
pub const Attribute = input.Attribute;
pub const Message = struct {
    topic: S,
    body: S,
    id: S = "",
    subject: S = "",
    timestamp_ms: ?i64 = null,
    attributes: []const Attribute = &.{},
};
pub const Subscription = struct {
    arn: S = "",
    endpoint: S,
    protocol: S,
    raw: bool = false,
    scope: enum { attributes, body } = .attributes,
    filter: Policy = .{},
};
pub const Outcome = struct { matched: bool = false, failure: ?anyerror = null };
pub const Target = struct {
    id: S,
    endpoint: S,
    kind: ?Kind = null,
    pub const Kind = enum { sqs, http, lambda };
};

pub const Dispatcher = struct {
    queues: ?*Emulator = null,
    http: ?*std.http.Client = null,
    base_endpoint: S = "",

    fn send(self: Dispatcher, a: A, endpoint: S, body: S, attrs: []const Attribute) !void {
        const emulator = self.queues orelse return error.SQSAdapterUnavailable;
        const name = if (c.starts(endpoint, "arn:")) c.suffix(endpoint, ':') else c.suffix(endpoint, '/');
        if (name.len == 0 or std.mem.findScalar(u8, name, '/') != null) return error.InvalidEndpoint;
        if (body.len > 16 * 1024 * 1024 or !@import("s3_xml.zig").validText(body)) return error.InvalidMessage;
        const db = &emulator.store;
        const io = emulator.io;
        const sorted = try a.dupe(Attribute, attrs);
        std.mem.sort(Attribute, sorted, {}, Attribute.less);
        try db.mutex.lock(io);
        defer db.mutex.unlock(io);
        db.begin(a);
        var commit = false;
        defer db.finish(commit);
        const data = db.get(try c.join(a, &.{ "queue", name })) orelse return error.NoSuchQueue;
        const queue = try std.json.parseFromSliceLeaky(input.Queue, a, data, .{});
        _ = try @import("sqs.zig").enqueue(db, a, io, name, body, sorted, queue.delay);
        commit = true;
    }

    fn post(self: Dispatcher, endpoint: S, mime: S, body: S, headers: []const std.http.Header) !void {
        const client = self.http orelse return error.HTTPAdapterUnavailable;
        if (!c.starts(endpoint, "http://") and !c.starts(endpoint, "https://")) return error.InvalidEndpoint;
        if (std.mem.findAny(u8, endpoint, "\r\n \x00") != null) return error.InvalidEndpoint;
        for (headers) |h| if (std.mem.findAny(u8, h.value, "\r\n\x00") != null) return error.InvalidHeader;
        const result = try client.fetch(.{
            .location = .{ .url = endpoint },
            .method = .POST,
            .payload = body,
            .headers = .{ .content_type = .{ .override = mime } },
            .extra_headers = headers,
            .redirect_behavior = .unhandled,
        });
        if (result.status.class() != .success) return error.UnexpectedStatus;
    }

    pub fn route(self: Dispatcher, a: A, target: Target, body: S) !void {
        const endpoint = target.endpoint;
        const kind: Target.Kind = target.kind orelse if (c.starts(endpoint, "arn:aws:sqs:")) .sqs else if (c.starts(endpoint, "arn:aws:lambda:")) .lambda else if (c.starts(endpoint, "http://") or c.starts(endpoint, "https://")) .http else return error.InvalidEndpoint;
        switch (kind) {
            .sqs => return self.send(a, endpoint, body, &.{}),
            .http => return self.post(endpoint, "application/json", body, &.{}),
            .lambda => return error.LambdaNotImplemented,
        }
    }

    /// Keep the result order identical to the requested ID order. An
    /// unavailable destination does not prevent attempts for later ones.
    pub fn dispatch(self: Dispatcher, a: A, targets: []const Target, ids: []const S, body: S) ![]?anyerror {
        var registry = std.StringHashMap(Target).init(a);
        for (targets) |target| {
            if (target.id.len == 0 or registry.contains(target.id)) return error.InvalidTarget;
            try registry.put(target.id, target);
        }
        const results = try a.alloc(?anyerror, ids.len);
        for (ids, results) |id, *result| {
            const t = registry.get(id) orelse {
                result.* = error.UnknownTarget;
                continue;
            };
            result.* = null;
            self.route(a, t, body) catch |err| {
                if (err == error.OutOfMemory or err == error.Canceled) return err;
                result.* = err;
            };
        }
        return results;
    }

    fn envelope(self: Dispatcher, a: A, sub: Subscription, msg: Message, stamp: S) !S {
        var attrs = c.object();
        for (msg.attributes) |attr| {
            const value = try c.from(a, .{ .Type = attr.kind, .Value = attr.value });
            try attrs.object.put(a, attr.name, value);
        }
        const arn = if (sub.arn.len != 0) sub.arn else msg.topic;
        const url: ?S = if (self.base_endpoint.len != 0 and arn.len != 0)
            try c.fmt(a, "{s}/?Action=Unsubscribe&SubscriptionArn={s}", .{ std.mem.trimEnd(u8, self.base_endpoint, "/"), try @import("signing.zig").encodeComponent(a, arn) })
        else
            null;
        return std.json.Stringify.valueAlloc(a, .{
            .Type = "Notification",
            .MessageId = msg.id,
            .TopicArn = msg.topic,
            .Subject = if (msg.subject.len > 0) msg.subject else @as(?S, null),
            .Message = msg.body,
            .Timestamp = stamp,
            .UnsubscribeURL = url,
            .MessageAttributes = if (msg.attributes.len > 0) attrs else @as(?c.V, null),
        }, .{ .emit_null_optional_fields = false });
    }

    const Prepared = struct {
        msg: Message,
        stamp: S,

        fn init(a: A, io: std.Io, message: Message) !Prepared {
            for ([_]S{ message.body, message.id, message.topic, message.subject }) |text| {
                if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidMessage;
            }
            for (message.attributes) |attr| {
                for ([_]S{ attr.name, attr.kind, attr.value }) |text| {
                    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidMessage;
                }
            }
            var msg = message;
            if (msg.id.len == 0) msg.id = try c.uuid(a, io);
            const stamp = try dates.format(a, msg.timestamp_ms orelse std.Io.Timestamp.now(io, .real).toMilliseconds(), .iso_millis);
            return .{ .msg = msg, .stamp = stamp };
        }
    };

    /// Send directly to one destination. Only fanout applies subscription filters.
    pub fn deliver(self: Dispatcher, io: std.Io, sub: Subscription, message: Message) !void {
        var scratch = std.heap.ArenaAllocator.init(c.heap);
        defer scratch.deinit();
        const a = scratch.allocator();
        return self.sendPrepared(a, sub, try .init(a, io, message));
    }

    fn sendPrepared(self: Dispatcher, a: A, sub: Subscription, prepared: Prepared) !void {
        const msg = prepared.msg;
        const stamp = prepared.stamp;
        if (!std.unicode.utf8ValidateSlice(self.base_endpoint) or !std.unicode.utf8ValidateSlice(sub.arn)) return error.InvalidEndpoint;
        const is = std.ascii.eqlIgnoreCase;
        if (is(sub.protocol, "lambda")) return error.LambdaNotImplemented;
        const queue = is(sub.protocol, "sqs");
        if (!queue and !is(sub.protocol, "http") and !is(sub.protocol, "https")) return error.UnsupportedProtocol;
        const payload = if (sub.raw) msg.body else try self.envelope(a, sub, msg, stamp);
        if (queue) return self.send(a, sub.endpoint, payload, if (sub.raw) msg.attributes else &.{});
        const headers = [_]std.http.Header{
            .{ .name = "x-amz-sns-message-type", .value = "Notification" },
            .{ .name = "x-amz-sns-message-id", .value = msg.id },
            .{ .name = "x-amz-sns-topic-arn", .value = msg.topic },
            .{ .name = "x-amz-sns-rawdelivery", .value = if (sub.raw) "true" else "false" },
            .{ .name = "x-amz-sns-subscription-arn", .value = sub.arn },
        };
        return self.post(sub.endpoint, "text/plain; charset=UTF-8", payload, headers[0..if (sub.arn.len == 0) @as(usize, 4) else 5]);
    }

    pub fn fanout(self: Dispatcher, a: A, io: std.Io, message: Message, subscriptions: []const Subscription) ![]Outcome {
        const prepared = try Prepared.init(a, io, message);
        const msg = prepared.msg;
        const outcomes = try a.alloc(Outcome, subscriptions.len);
        var scratch = std.heap.ArenaAllocator.init(c.heap);
        defer scratch.deinit();
        const temp = scratch.allocator();
        for (subscriptions, outcomes) |sub, *outcome| {
            defer _ = scratch.reset(.{ .retain_with_limit = 65536 });
            outcome.* = .{ .matched = switch (sub.scope) {
                .attributes => sub.filter.matchAttributes(msg.attributes),
                .body => try sub.filter.matchBody(temp, msg.body),
            } };
            if (!outcome.matched) continue;
            self.sendPrepared(temp, sub, prepared) catch |err| {
                if (err == error.OutOfMemory or err == error.Canceled) return err;
                outcome.failure = err;
            };
        }
        return outcomes;
    }
};

test "raw messages retain attributes, envelopes carry identity and fanout continues after failures" {
    const t = std.testing;
    var app = try Emulator.init(t.io, .{});
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try app.request(a, .{ .method = .POST, .path = "sqs/", .query = "Action=CreateQueue&QueueName=jobs" });
    try t.expectEqual(.ok, result.status);
    const dispatcher = Dispatcher{ .queues = &app, .base_endpoint = "http://localhost:9000" };
    const jobs = "arn:aws:sqs:us-east-1:000000000000:jobs";
    const subs = [_]Subscription{
        .{ .protocol = "SQS", .endpoint = jobs, .arn = "arn:example" },
        .{ .protocol = "lambda", .endpoint = "test" },
        .{ .protocol = "sqs", .endpoint = jobs, .raw = true, .filter = try Policy.parse(a, "{\"n\":[2]}") },
        .{ .protocol = "sqs", .endpoint = jobs, .scope = .body, .filter = try Policy.parse(a, "{\"n\":[3]}") },
        .{ .protocol = "sqs", .endpoint = "unknown" },
        .{ .protocol = "email", .endpoint = "ignored" },
    };
    const out = try dispatcher.fanout(a, t.io, .{ .topic = "test", .body = "{\"n\":2}", .timestamp_ms = 0, .attributes = &.{
        .{ .name = "n", .kind = "Number", .value = "2" },
    } }, &subs);
    try t.expect(out[0].matched and out[0].failure == null);
    try t.expectEqual(error.LambdaNotImplemented, out[1].failure.?);
    try t.expect(out[2].matched and out[2].failure == null);
    try t.expect(!out[3].matched);
    try t.expectEqual(error.NoSuchQueue, out[4].failure.?);
    try t.expectEqual(error.UnsupportedProtocol, out[5].failure.?);
    const messages = try c.list(&app.store, a, "msg/jobs/");
    try t.expectEqual(2, messages.len);
    const envelope = try c.parse(a, try c.str(messages[0], "body"));
    try t.expectEqual(36, c.text(envelope, "MessageId").len);
    try t.expectEqualStrings("1970-01-01T00:00:00.000Z", c.text(envelope, "Timestamp"));
    try t.expect(std.mem.endsWith(u8, c.text(envelope, "UnsubscribeURL"), "arn%3Aexample"));
    try t.expectEqualStrings("2", c.text(c.get(c.get(envelope, "MessageAttributes"), "n"), "Value"));
    try t.expectEqualStrings("{\"n\":2}", c.text(messages[1], "body"));
    try t.expectEqualStrings("2", c.text((try c.array(messages[1], "attrs"))[0], "value"));
    const outcomes = try dispatcher.dispatch(a, &.{
        .{ .id = "job", .endpoint = jobs },
        .{ .id = "disabled", .endpoint = "arn:aws:lambda:us-east-1:000000000000:function:x" },
    }, &.{ "unknown", "disabled", "job" }, "again");
    try t.expectEqual(error.UnknownTarget, outcomes[0].?);
    try t.expectEqual(error.LambdaNotImplemented, outcomes[1].?);
    try t.expect(outcomes[2] == null);
}

test "direct delivery skips subscription filtering and releases its temporary envelope" {
    const t = std.testing;
    var app = try Emulator.init(t.io, .{});
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const create = try app.request(a, .{ .method = .POST, .path = "sqs/", .query = "Action=CreateQueue&QueueName=tasks" });
    try t.expectEqual(.ok, create.status);
    const dispatcher = Dispatcher{ .queues = &app };
    const sub = Subscription{ .protocol = "sqs", .endpoint = "tasks", .filter = try Policy.parse(a, "{\"k\":[\"absent\"]}") };
    const message = Message{ .topic = "work", .body = "start" };
    try dispatcher.deliver(t.io, sub, message);
    try t.expectError(error.InvalidMessage, dispatcher.deliver(t.io, sub, .{ .topic = "work", .body = "\xff" }));
    try t.expectError(error.SQSAdapterUnavailable, (Dispatcher{}).deliver(t.io, sub, message));
    try t.expectError(error.HTTPAdapterUnavailable, dispatcher.deliver(t.io, .{ .protocol = "http", .endpoint = "http://localhost/" }, message));
    _ = arena.reset(.free_all);
    const messages = try c.list(&app.store, a, "msg/tasks/");
    try t.expectEqual(1, messages.len);
    const envelope = try c.parse(a, try c.str(messages[0], "body"));
    try t.expectEqualStrings("start", c.text(envelope, "Message"));
}

test "HTTP adapters deliver on loopback, report a non-2xx and preserve the SNS identity" {
    const t = std.testing;
    const io = t.io;
    const local = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try local.listen(io, .{});
    defer listener.deinit(io);
    const Peer = struct {
        result: anyerror!void = error.ReceiverDidNotRun,

        // A failure on either side must unblock the other side's accept or
        // connect before joining. The test owns the listener until then.
        fn stop(server: *const std.Io.net.Server, net: std.Io) void {
            const socket = std.Io.net.Stream{ .socket = server.socket };
            socket.shutdown(net, .both) catch {};
        }

        fn run(self: *@This(), server: *std.Io.net.Server, net: std.Io) void {
            self.result = receive(server, net);
            self.result catch stop(server, net);
        }

        fn receive(server: *std.Io.net.Server, net: std.Io) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            for (0..3) |i| {
                const sock = try server.accept(net);
                defer sock.close(net);
                var in_buf: [4096]u8 = undefined;
                var out_buf: [1024]u8 = undefined;
                var rd = sock.reader(net, &in_buf);
                var wr = sock.writer(net, &out_buf);
                var http = std.http.Server.init(&rd.interface, &wr.interface);
                var req = try http.receiveHead();
                try t.expectEqual(.POST, req.head.method);
                try t.expectEqualStrings("/notify", req.head.target);
                var headers = req.iterateHeaders();
                var got_type = false;
                var got_raw = false;
                var got_id = false;
                while (headers.next()) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "content-type")) got_type = eq(h.value, if (i == 2) "application/json" else "text/plain; charset=UTF-8");
                    if (eq(h.name, "x-amz-sns-rawdelivery")) got_raw = eq(h.value, if (i == 0) "false" else "true");
                    if (eq(h.name, "x-amz-sns-message-id")) got_id = eq(h.value, "id");
                }
                var buf: [256]u8 = undefined;
                const body = try (try req.readerExpectContinue(&buf)).allocRemaining(a, .limited(4096));
                try req.respond("", .{ .status = if (i == 1) .service_unavailable else .ok, .keep_alive = false });
                try t.expect(got_type);
                if (i < 2) try t.expect(got_raw and got_id);
                if (i == 0) {
                    const doc = try c.parse(a, body);
                    try t.expectEqualStrings("id", c.text(doc, "MessageId"));
                    try t.expectEqualStrings("example", c.text(doc, "Message"));
                } else try t.expectEqualStrings("example", body);
            }
        }
    };
    // Keep the receiver, listener and result live until the worker has
    // actually returned, including its completion notification.
    var peer: Peer = .{};
    {
        const thread = try std.Thread.spawn(.{}, Peer.run, .{ &peer, &listener, io });
        defer thread.join();
        errdefer Peer.stop(&listener, io);
        // One numeric loopback address needs no concurrent resolution. Use
        // an inline resolver to avoid Zig 0.16's late Future futex wake.
        // The peer still accepts real connections on its own thread.
        var client_io: std.Io.Threaded = .init_single_threaded;
        var client = std.http.Client{ .allocator = t.allocator, .io = client_io.io() };
        defer client.deinit();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const endpoint = try c.fmt(a, "http://127.0.0.1:{d}/notify", .{listener.socket.address.getPort()});
        const dispatcher = Dispatcher{ .http = &client };
        const out = try dispatcher.fanout(a, io, .{ .id = "id", .topic = "topic", .body = "example" }, &.{
            .{ .endpoint = endpoint, .protocol = "http" },
            .{ .endpoint = endpoint, .protocol = "http", .raw = true },
        });
        try t.expect(out[0].failure == null);
        try t.expectEqual(error.UnexpectedStatus, out[1].failure.?);
        try dispatcher.route(a, .{ .id = "event", .endpoint = endpoint }, "example");
    }
    try peer.result;
}
