const std = @import("std");
const c = @import("core.zig");
const input = @import("sqs_input.zig");
const Wire = @import("sqs_wire.zig");
const S = c.S;
const eq = c.eq;
const Attr = enum {
    ApproximateNumberOfMessages,
    ApproximateNumberOfMessagesDelayed,
    ApproximateNumberOfMessagesNotVisible,
    ContentBasedDeduplication,
    CreatedTimestamp,
    DeduplicationScope,
    DelaySeconds,
    FifoQueue,
    FifoThroughputLimit,
    KmsDataKeyReusePeriodSeconds,
    KmsMasterKeyId,
    LastModifiedTimestamp,
    MaximumMessageSize,
    MessageRetentionPeriod,
    Policy,
    QueueArn,
    ReceiveMessageWaitTimeSeconds,
    RedriveAllowPolicy,
    RedrivePolicy,
    SqsManagedSseEnabled,
    VisibilityTimeout,
};

fn available(db: *c.Store, w: Wire, name: S, q: input.Queue) !c.V {
    const a = w.a;
    const now = c.Io.Timestamp.now(w.io, .awake).toMilliseconds();
    var visible: usize = 0;
    var delayed: usize = 0;
    var inflight: usize = 0;
    const prefix = try c.join(a, &.{ "msg", name, "" });
    var it = db.map.iterator();
    var arena = std.heap.ArenaAllocator.init(c.heap);
    defer arena.deinit();
    while (it.next()) |e| {
        if (!c.starts(e.key_ptr.*, prefix)) continue;
        if (try std.fmt.parseInt(i64, e.value_ptr.mime, 10) <= now) {
            visible += 1;
        } else {
            defer _ = arena.reset(.{ .retain_with_limit = 8192 });
            const state = try std.json.parseFromSliceLeaky(struct { count: u64 }, arena.allocator(), e.value_ptr.data, .{ .ignore_unknown_fields = true });
            if (state.count == 0) delayed += 1 else inflight += 1;
        }
    }
    var result = c.object();
    const fifo = std.mem.endsWith(u8, name, ".fifo");
    for (std.enums.values(Attr)) |attr| {
        const label = @tagName(attr);
        var value: ?S = switch (attr) {
            .ApproximateNumberOfMessages => try c.encode(a, visible),
            .ApproximateNumberOfMessagesNotVisible => try c.encode(a, inflight),
            .ApproximateNumberOfMessagesDelayed => try c.encode(a, delayed),
            .QueueArn => try c.fmt(a, "arn:aws:sqs:{s}:000000000000:{s}", .{ db.sqs_region, name }),
            .CreatedTimestamp => try c.encode(a, @divTrunc(q.created, 1000)),
            .LastModifiedTimestamp => try c.encode(a, @divTrunc(q.modified, 1000)),
            .VisibilityTimeout => try c.encode(a, q.visibility),
            .DelaySeconds => try c.encode(a, q.delay),
            .ReceiveMessageWaitTimeSeconds => try c.encode(a, q.wait_time),
            .MessageRetentionPeriod => "345600",
            .MaximumMessageSize => "262144",
            .SqsManagedSseEnabled => "true",
            .FifoQueue => if (fifo) "true" else null,
            .ContentBasedDeduplication => if (fifo) "false" else null,
            .DeduplicationScope => if (fifo) "queue" else null,
            .FifoThroughputLimit => if (fifo) "perQueue" else null,
            else => null,
        };
        switch (attr) {
            .ApproximateNumberOfMessages, .ApproximateNumberOfMessagesDelayed, .ApproximateNumberOfMessagesNotVisible, .QueueArn, .CreatedTimestamp, .LastModifiedTimestamp, .VisibilityTimeout, .DelaySeconds, .ReceiveMessageWaitTimeSeconds => {},
            else => for (q.settings) |setting| {
                if (eq(setting.name, label) and setting.value.len > 0) value = setting.value;
            },
        }
        if (value) |v| try result.object.put(a, label, c.string(v));
    }
    return result;
}
pub fn get(db: *c.Store, w: Wire, form: input.Form, name: S, q: input.Queue) !c.Response {
    const a = w.a;
    var requested: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (1..form.values.count() + 1) |i| {
        const label = form.get(try c.fmt(a, "AttributeName.{d}", .{i}));
        if (label.len == 0) break;
        if (!eq(label, "All") and std.meta.stringToEnum(Attr, label) == null) return w.fault("InvalidAttributeName", "The specified attribute name is invalid.");
        try requested.put(a, label, {});
    }
    var selected = c.object();
    if (requested.count() > 0) {
        const all = try available(db, w, name, q);
        if (requested.contains("All")) selected = all else for (requested.keys()) |label| {
            if (all.object.get(label)) |v| try selected.object.put(a, label, v);
        }
    }
    if (w.is_json) return w.json(.{ .Attributes = selected });
    var out: c.Io.Writer.Allocating = .init(a);
    var it = selected.object.iterator();
    while (it.next()) |kv| try out.writer.print("<Attribute><Name>{s}</Name><Value>{s}</Value></Attribute>", .{ kv.key_ptr.*, try c.xml(a, kv.value_ptr.string) });
    return w.response(out.written());
}
