//! Lazy EventBridge scheduled-rule delivery. Requests run under the store
//! lock, so delivery happens at most once per minute bucket during any
//! exclusive request, through that request's journal. A delivered event and
//! its recorded bucket therefore commit or roll back together, and a restart
//! never redelivers a consumed bucket.
const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const Store = c.Store;
const dates = @import("dates.zig");
const schedule_expr = @import("schedule_expr.zig");

/// Persisted per-rule schedule state. `anchor` is the expression's start
/// time; `last` is the newest delivered bucket.
pub const ScheduleState = struct {
    anchor: i64,
    last: i64 = 0,
};

pub const prefix = "schedule/";

pub fn stateKey(a: A, rule: S) !S {
    return c.join(a, &.{ "schedule", rule });
}

/// State keys are "schedule/" plus the rule's store key, which already
/// starts with "rule/". Strip the schedule prefix back off.
fn ruleOf(key: S) S {
    return key[prefix.len..];
}

/// Call whenever a rule is saved: anchor a new expression, keep the state of
/// an unchanged one and drop the state when the schedule is removed.
pub fn reset(db: *Store, a: A, rule: S, expr: S, old_expr: S, now: i64) !void {
    const key = try stateKey(a, rule);
    if (expr.len == 0) {
        if (std.mem.trim(u8, old_expr, " \t\r\n").len > 0) try db.remove(key);
        return;
    }
    if (std.mem.trim(u8, old_expr, " \t\r\n").len > 0 and c.eq(old_expr, expr)) return;
    try db.saveDocument(key, try c.encode(a, ScheduleState{ .anchor = now, .last = 0 }));
}

/// Adopt imported or upgraded rules that carry a schedule without state.
fn adopt(db: *Store, a: A, now: i64) !void {
    const source = "rule/";
    for (try db.keys(a, source)) |rule| {
        const doc = c.parse(a, db.get(rule) orelse continue) catch continue;
        const expr = c.text(doc, "ScheduleExpression");
        if (expr.len == 0) continue;
        const key = try stateKey(a, rule);
        if (db.get(key) == null) {
            try db.saveDocument(key, try c.encode(a, ScheduleState{ .anchor = now, .last = 0 }));
        }
    }
}

fn envelope(a: A, io: c.Io, doc: V, bucket: i64) ![]const u8 {
    const time = try dates.format(a, bucket * 1000, .iso_millis);
    const id = try c.uuid(a, io);
    return c.encode(a, .{
        .version = "0",
        .id = id,
        .@"detail-type" = "Scheduled Event",
        .source = "aws.events",
        .account = "123456789012",
        .time = time,
        .region = "us-east-1",
        .resources = [_]S{try a.dupe(u8, c.text(doc, "Arn"))},
        .detail = std.json.Value{ .object = .empty },
    });
}

/// Deliver due scheduled events. Runs at most once per minute bucket under
/// the caller's exclusive store transaction. Per-rule failures are logged and
/// skipped; only allocation failures propagate and roll the request back.
pub fn tick(db: *Store, a: A, io: c.Io, now: i64) !void {
    const minute = @divFloor(now, 60);
    if (minute == db.tick_minute) return;
    db.tick_minute = minute;
    var arena = std.heap.ArenaAllocator.init(c.heap);
    defer arena.deinit();
    const scan = arena.allocator();
    adopt(db, scan, now) catch return error.OutOfMemory;
    for (try db.keys(scan, prefix)) |skey| {
        const rule = ruleOf(skey);
        deliverRule(db, a, io, scan, rule, skey, now) catch |err| switch (err) {
            error.OutOfMemory, error.StoreFull, error.Canceled => return err,
            else => std.log.scoped(.schedule).warn("rule {s}: {s}", .{ rule, @errorName(err) }),
        };
    }
}

fn deliverRule(db: *Store, a: A, io: c.Io, scan: A, rule: S, skey: S, now: i64) !void {
    const raw = db.get(rule) orelse {
        // A rule that disappeared without cleanup leaves stale state.
        try db.remove(skey);
        return;
    };
    const doc = c.parse(scan, raw) catch return;
    const expr = c.text(doc, "ScheduleExpression");
    if (expr.len == 0) {
        try db.remove(skey);
        return;
    }
    if (!c.eq(c.text(doc, "State"), "ENABLED")) return;
    const state = std.json.parseFromSliceLeaky(ScheduleState, scan, db.get(skey).?, .{ .allocate = .alloc_always }) catch return;
    const kind = schedule_expr.parse(scan, expr) catch {
        // Stored under Flocigo's loose validation. Without a parseable form
        // no bucket is ever due, like an expression that never matches.
        return;
    };
    const bucket = schedule_expr.due(kind, state.anchor, state.last, now) orelse return;
    if (bucket < state.anchor) return;
    const body = try envelope(a, io, doc, bucket);
    const event = try c.parse(a, body);
    try @import("event_targets.zig").deliver(db, a, io, try @import("events.zig").targetKey(a, rule), event, body);
    try db.saveDocument(try stateKey(a, rule), try c.encode(a, ScheduleState{ .anchor = state.anchor, .last = bucket }));
}
