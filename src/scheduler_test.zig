//! Scheduled EventBridge rules run against an in-process emulator. Delivery
//! goes through real SQS queue state with synthetic clocks, so the tests also
//! cover redelivery boundaries, disabled rules, adoption of imported rules
//! and stale-state cleanup.
const std = @import("std");
const c = @import("core.zig");
const api = @import("root.zig");
const events = @import("events.zig");
const scheduler = @import("scheduler.zig");
const dates = @import("dates.zig");

const A = c.A;
const S = c.S;

const rule_arn = "arn:aws:events:us-east-1:000000000000:rule/team/clock";
const cron_rule_arn = "arn:aws:events:us-east-1:000000000000:rule/team/minute";

fn tickNow(app: *api.Emulator, a: A, io: c.Io, now: i64) !void {
    // Delivery mutates the store, so a direct call needs the caller to hold
    // the same journal an exclusive request would provide.
    app.store.begin(a);
    defer app.store.finish(true);
    return scheduler.tick(&app.store, a, io, now);
}

fn queueLength(db: *c.Store, a: A, name: S) !usize {
    const prefix = try std.mem.concat(a, u8, &.{ "msg/", name, "/" });
    return (try db.keys(a, prefix)).len;
}

fn stateOf(db: *c.Store, a: A, rule: S) !?scheduler.ScheduleState {
    const raw = db.get(try scheduler.stateKey(a, rule)) orelse return null;
    return try std.json.parseFromSliceLeaky(scheduler.ScheduleState, a, raw, .{ .allocate = .alloc_always });
}

fn eventApi(app: *api.Emulator, a: A, op: S, body: S) !c.Response {
    var r = c.Request{ .method = .POST, .path = "eventbridge/", .query = "", .body = body };
    try r.headers.append(a, .{ .name = "x-amz-target", .value = try c.fmt(a, "AWSEvents.{s}", .{op}) });
    const result = try app.request(a, r);
    if (result.status != .ok) {
        std.debug.print("[tst] {s} body={s} status={d} reply={s}\n", .{ op, body, @intFromEnum(result.status), result.body });
    }
    return result;
}

fn createSchedule(app: *api.Emulator, a: A, name: S, queue: S, expr: S) !void {
    var body: std.Io.Writer.Allocating = .init(a);
    try body.writer.print("Action=CreateQueue&QueueName={s}", .{queue});
    _ = try app.request(a, .{ .method = .POST, .path = "sqs/", .query = "", .body = body.written() });
    _ = try eventApi(app, a, "CreateEventBus", "{\"Name\":\"team\"}");
    const rule_body = try std.fmt.allocPrint(a,
        \\{{"EventBusName":"team","Name":"{s}","State":"ENABLED","ScheduleExpression":"{s}"}}
    , .{ name, expr });
    _ = try eventApi(app, a, "PutRule", rule_body);
    const targets_body = try std.fmt.allocPrint(a,
        \\{{"EventBusName":"team","Rule":"{s}","Targets":[{{"Id":"relay","Arn":"arn:aws:sqs:us-east-1:000000000000:{s}"}}]}}
    , .{ name, queue });
    _ = try eventApi(app, a, "PutTargets", targets_body);
}

fn bodyOfNewest(db: *c.Store, a: A, name: S) !S {
    const prefix = try std.mem.concat(a, u8, &.{ "msg/", name, "/" });
    const keys = try db.keys(a, prefix);
    return c.text(try c.parse(a, db.get(keys[keys.len - 1]).?), "body");
}

test "rate rules deliver one event per bucket and never redeliver" {
    const t = std.testing;
    var app = try api.Emulator.init(t.io, .{});
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const db = &app.store;

    try createSchedule(&app, a, "clock", "jobs", "rate(1 minute)");
    var state = (try stateOf(db, a, "rule/team/clock")).?;
    const anchor = state.anchor;

    // No bucket has elapsed, so nothing is delivered.
    try tickNow(&app, a, t.io, anchor + 5);
    try t.expectEqual(@as(usize, 0), try queueLength(db, a, "jobs"));

    try tickNow(&app, a, t.io, anchor + 65);
    try t.expectEqual(@as(usize, 1), try queueLength(db, a, "jobs"));
    state = (try stateOf(db, a, "rule/team/clock")).?;
    try t.expectEqual(@as(i64, anchor + 60), state.last);
    try t.expectEqual(@as(i64, anchor), state.anchor);

    // The same bucket never redelivers, in the same or the next scan.
    try tickNow(&app, a, t.io, anchor + 66);
    try t.expectEqual(@as(usize, 1), try queueLength(db, a, "jobs"));

    // The envelope looks like a Scheduled Event.
    const event = try c.parse(a, try bodyOfNewest(db, a, "jobs"));
    try t.expectEqualStrings("0", c.text(event, "version"));
    try t.expectEqualStrings("aws.events", c.text(event, "source"));
    try t.expectEqualStrings("Scheduled Event", c.text(event, "detail-type"));
    try t.expectEqualStrings(rule_arn, c.get(event, "resources").array.items[0].string);
    try t.expectEqual(@as(usize, 0), c.get(event, "detail").object.count());
    const stamp = try dates.format(a, (anchor + 60) * 1000, .iso_millis);
    try t.expectEqualStrings(stamp, c.text(event, "time"));

    // The next bucket delivers again.
    try tickNow(&app, a, t.io, anchor + 130);
    try t.expectEqual(@as(usize, 2), try queueLength(db, a, "jobs"));

    // A disabled rule keeps its anchor without firing.
    _ = try eventApi(&app, a, "DisableRule", "{\"EventBusName\":\"team\",\"Name\":\"clock\"}");
    try tickNow(&app, a, t.io, anchor + 190);
    try t.expectEqual(@as(usize, 2), try queueLength(db, a, "jobs"));
    try t.expectEqual(@as(i64, anchor + 120), (try stateOf(db, a, "rule/team/clock")).?.last);
}

test "cron rules fire on minute boundaries and stale state heals" {
    const t = std.testing;
    var app = try api.Emulator.init(t.io, .{});
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const db = &app.store;

    try createSchedule(&app, a, "minute", "clock", "cron(* * * * ? *)");
    var state = (try stateOf(db, a, "rule/team/minute")).?;
    const anchor = state.anchor;
    const first_due = @divFloor(anchor, 60) * 60 + 61; // one second after the next boundary

    // The anchor minute itself is skipped: the bucket would predate the rule.
    try tickNow(&app, a, t.io, anchor);
    try t.expectEqual(@as(usize, 0), try queueLength(db, a, "clock"));

    try tickNow(&app, a, t.io, first_due);
    try t.expectEqual(@as(usize, 1), try queueLength(db, a, "clock"));
    state = (try stateOf(db, a, "rule/team/minute")).?;
    try t.expectEqual(first_due - 1, state.last);
    const stamp = try dates.format(a, state.last * 1000, .iso_millis);
    const event = try c.parse(a, try bodyOfNewest(db, a, "clock"));
    try t.expectEqualStrings(cron_rule_arn, c.get(event, "resources").array.items[0].string);
    try t.expectEqualStrings(stamp, c.text(event, "time"));

    // The same bucket stays consumed.
    try tickNow(&app, a, t.io, first_due + 1);
    try t.expectEqual(@as(usize, 1), try queueLength(db, a, "clock"));

    // A rule document that disappeared without cleanup loses its state, and
    // an adopted rule without state anchors at that same scan. Simulate an
    // import by dropping the adopted rule's state row.
    _ = try eventApi(&app, a, "PutRule", "{\"EventBusName\":\"team\",\"Name\":\"adopted\",\"State\":\"ENABLED\",\"ScheduleExpression\":\"rate(1 day)\"}");
    db.begin(a);
    try db.remove("rule/team/minute");
    try db.remove(try scheduler.stateKey(a, "rule/team/adopted"));
    db.finish(true);
    const adoption_tick = first_due + 61; // a later minute bucket
    try tickNow(&app, a, t.io, adoption_tick);
    try t.expectEqual(@as(?scheduler.ScheduleState, null), try stateOf(db, a, "rule/team/minute"));
    const adopted = (try stateOf(db, a, "rule/team/adopted")).?;
    try t.expectEqual(adoption_tick, adopted.anchor);
    try t.expectEqual(@as(i64, 0), adopted.last);
    try t.expectEqual(@as(usize, 1), try queueLength(db, a, "clock"));
}

test "a failing target blocks neither its siblings nor the bucket" {
    const t = std.testing;
    var app = try api.Emulator.init(t.io, .{});
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const db = &app.store;

    try createSchedule(&app, a, "clock", "jobs", "rate(1 minute)");
    const state = (try stateOf(db, a, "rule/team/clock")).?;
    const anchor = state.anchor;
    // A second target on the same rule points at a queue whose document was
    // corrupted, so its delivery fails deterministically on every tick.
    _ = try eventApi(&app, a, "PutTargets",
        \\{"EventBusName":"team","Rule":"clock","Targets":[
        \\{"Id":"relay","Arn":"arn:aws:sqs:us-east-1:000000000000:jobs"},
        \\{"Id":"broken","Arn":"arn:aws:sqs:us-east-1:000000000000:dead"}]}
    );
    db.begin(a);
    try db.save("queue/dead", "{{corrupt");
    db.finish(true);

    for ([_]struct { off: i64, expected: usize }{
        .{ .off = 5, .expected = 0 },
        .{ .off = 65, .expected = 1 },
        .{ .off = 66, .expected = 1 },
        .{ .off = 130, .expected = 2 },
    }) |step| {
        try tickNow(&app, a, t.io, anchor + step.off);
        try t.expectEqual(step.expected, try queueLength(db, a, "jobs"));
    }

    // The healthy sibling received valid envelopes with the rule owner's
    // account, as the resources ARN carries.
    const event = try c.parse(a, try bodyOfNewest(db, a, "jobs"));
    try t.expectEqualStrings("000000000000", c.text(event, "account"));
    try t.expectEqualStrings(rule_arn, c.get(event, "resources").array.items[0].string);
    const last = (try stateOf(db, a, "rule/team/clock")).?.last;
    try t.expectEqual(anchor + 120, last);
}
