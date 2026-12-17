//! EventBridge bus/rule HTTP operations plus the separate event-ingress
//! protocol. Buses and rules are durable, subscriptions are per-process.
const std = @import("std");
const c = @import("core.zig");
const targets = @import("event_targets.zig");
const pattern = @import("event_pattern.zig");
const scheduler = @import("scheduler.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const Io = c.Io;
const Response = c.Response;
const Store = c.Store;
const eq = c.eq;
const fmt = c.fmt;
const text = c.text;
const get = c.get;
const json = c.json;
const arn = "arn:aws:events:us-east-1:000000000000:";

const Op = enum {
    CreateEventBus,
    DeleteEventBus,
    DescribeEventBus,
    ListEventBuses,
    PutRule,
    DescribeRule,
    DeleteRule,
    ListRules,
    EnableRule,
    DisableRule,
    PutTargets,
    ListTargetsByRule,
    RemoveTargets,
    PutEvents,
    TestEventPattern,
};
pub fn fault(a: A, code: S, message: S) !Response {
    var res = try c.toJson(a, .{ .__type = code, .Message = if (message.len != 0) message else null });
    res.status = .bad_request;
    try res.add(a, "x-amzn-ErrorType", code);
    return res;
}
fn validName(name: S, limit: usize, slash: bool) bool {
    if (name.len == 0 or name.len > limit) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.' and !(slash and ch == '/')) return false;
    return true;
}
fn validSchedule(value: S) bool {
    const expr = std.mem.trim(u8, value, " \r\n\t");
    if ((!c.starts(expr, "rate(") and !c.starts(expr, "cron(")) or !std.mem.endsWith(u8, expr, ")")) return false;
    var parts = std.mem.tokenizeAny(u8, expr[5 .. expr.len - 1], " \t\n\r");
    if (c.starts(expr, "cron(")) {
        var count: usize = 0;
        while (parts.next() != null) count += 1;
        return count == 6 or count == 7;
    }
    const n = std.fmt.parseInt(usize, parts.next() orelse return false, 10) catch return false;
    const unit = parts.next() orelse return false;
    if (n == 0 or parts.next() != null) return false;
    return if (n == 1) eq(unit, "minute") or eq(unit, "hour") or eq(unit, "day") else eq(unit, "minutes") or eq(unit, "hours") or eq(unit, "days");
}
fn normalize(bus: S) S {
    if (std.mem.trim(u8, bus, " \t").len == 0) return "default";
    if (c.starts(bus, "arn:aws:events:")) {
        for ([_]S{ ":event-bus/", ":eventbus/" }) |marker| if (std.mem.find(u8, bus, marker)) |pos| return bus[pos + marker.len ..];
    }
    return bus;
}
fn rulePrefix(a: A, bus: S) !S {
    // Slashes are legal in bus names. Escape the separator to avoid
    // treating rules belonging to "a/b" as children of bus "a".
    const component = try std.mem.replaceOwned(u8, a, bus, "/", "%2F");
    return c.join(a, &.{ "rule", component, "" });
}
pub fn targetKey(a: A, rule: S) !S {
    return c.join(a, &.{ "targets", rule });
}
pub fn create(db: *Store, a: A, io: Io, name: S) !Response {
    if (!validName(name, 256, true)) return fault(a, "InvalidParameterException", "Parameter Name is not valid.");
    const k = try c.join(a, &.{ "bus", name });
    if (db.get(k) != null) return fault(a, "ResourceAlreadyExistsException", try fmt(a, "Event bus {s} already exists.", .{name}));
    const now = Io.Timestamp.now(io, .real).toSeconds();
    const id = try fmt(a, arn ++ "event-bus/{s}", .{name});
    try db.save(k, try c.encode(a, .{ .Name = name, .Arn = id, .CreationTime = now, .LastModifiedTime = now }));
    return json(a, .{ .EventBusArn = id });
}
fn list(db: *Store, a: A, v: V, prefix: S, buses: bool) !Response {
    const size = c.number(v, "Limit", 1, 100) catch 100;
    const name_prefix = text(v, "NamePrefix");
    const token = text(v, "NextToken");
    const after = c.decodeToken(a, token) catch return fault(a, "InvalidNextTokenException", "NextToken is not valid.");
    var items: std.ArrayList(V) = .empty;
    var last: S = "";
    var next: ?S = null;
    for (try db.keys(a, prefix)) |k| {
        const name = k[prefix.len..];
        if (!c.starts(name, name_prefix) or std.mem.order(u8, name, after) != .gt) continue;
        if (items.items.len == size) {
            const enc = std.base64.url_safe_no_pad.Encoder;
            next = enc.encode(try a.alloc(u8, enc.calcSize(last.len)), last);
            break;
        }
        last = name;
        try items.append(a, try c.parse(a, db.get(k).?));
    }
    return if (buses) c.toJson(a, .{ .EventBuses = items.items, .NextToken = next }) else c.toJson(a, .{ .Rules = items.items, .NextToken = next });
}
fn putRule(db: *Store, a: A, io: Io, v: V, bus: S, k: S) !Response {
    const name = text(v, "Name");
    const schedule = text(v, "ScheduleExpression");
    const filter = text(v, "EventPattern");
    if (!validName(name, 64, false)) return fault(a, "InvalidParameterException", "Parameter Name is not valid.");
    if (schedule.len == 0 and filter.len == 0) return fault(a, "InvalidParameterException", "At least one of EventPattern or ScheduleExpression must be specified.");
    if (schedule.len > 0 and !validSchedule(schedule)) return fault(a, "InvalidParameterException", "Parameter ScheduleExpression is not valid.");
    if (filter.len > 0) {
        const doc = c.parse(a, filter) catch |err| {
            if (err == error.OutOfMemory) return err;
            return fault(a, "InvalidEventPatternException", "Event pattern is not valid. Reason: Pattern must be valid JSON.");
        };
        if (try pattern.ruleIssue(a, doc)) |reason| return fault(a, "InvalidEventPatternException", try fmt(a, "Event pattern is not valid. Reason: {s}", .{reason}));
    }
    if (text(v, "Description").len > 512) return fault(a, "InvalidParameterException", "Parameter Description is not valid.");
    const old = if (db.get(k)) |raw| try c.parse(a, raw) else V.null;
    const state = c.str(v, "State") catch c.str(old, "State") catch "ENABLED";
    if (!eq(state, "ENABLED") and !eq(state, "DISABLED")) return fault(a, "InvalidParameterException", "Parameter State is not valid.");
    const resource = if (eq(bus, "default")) name else try c.join(a, &.{ bus, name });
    const id = try fmt(a, arn ++ "rule/{s}", .{resource});
    var rule = try c.from(a, .{ .Name = name, .Arn = id, .EventBusName = bus, .State = state });
    for ([_]S{ "Description", "EventPattern", "ScheduleExpression", "RoleArn", "ManagedBy" }) |field| {
        const value = c.str(v, field) catch if (eq(field, "ManagedBy")) text(old, field) else "";
        if (value.len > 0) try rule.object.put(a, field, c.string(value));
    }
    try db.save(k, try c.encode(a, rule));
    // The scheduler anchors a new expression, keeps an unchanged one and
    // drops state when the rule no longer carries a schedule.
    try scheduler.reset(db, a, k, schedule, text(old, "ScheduleExpression"), Io.Timestamp.now(io, .real).toSeconds());
    return json(a, .{ .RuleArn = id });
}
fn testPattern(a: A, v: V, sdk: bool) !Response {
    const filter = text(v, "EventPattern");
    const event = text(v, "Event");
    if (filter.len == 0) return targets.fault(a, "ValidationException", "EventPattern is required.");
    if (event.len == 0) return targets.fault(a, "ValidationException", "Event is required.");
    const doc = c.parse(a, filter) catch V.null;
    if (try pattern.issue(a, doc)) |reason| return targets.fault(a, "InvalidEventPatternException", try fmt(a, "Event pattern is not valid. Reason: {s}", .{reason}));
    const obj = c.parse(a, event) catch return targets.fault(a, "ValidationException", "Event must be a valid JSON object.");
    if (obj != .object) return targets.fault(a, "ValidationException", "Event must be a valid JSON object.");
    const matched = pattern.matches(doc, obj);
    return if (sdk) json(a, .{ .Result = matched }) else json(a, .{ .Event = matched });
}
const Result = struct { EventId: ?S = null, ErrorCode: ?S = null, ErrorMessage: ?S = null };
fn ingest(db: *Store, a: A, io: Io, entry: V, timestamp: S) !Result {
    const bus = normalize(text(entry, "EventBusName"));
    if (db.get(try c.join(a, &.{ "bus", bus })) == null) return .{ .ErrorCode = "ResourceNotFoundException", .ErrorMessage = try fmt(a, "Event bus {s} does not exist.", .{bus}) };
    const source = text(entry, "Source");
    if (!validName(source, std.math.maxInt(usize), false)) return .{ .ErrorCode = "InvalidParameterException", .ErrorMessage = "Parameter Source is not valid. Reason: only alphanumeric characters, '.', '_' and '-' are allowed." };
    const detail = c.parse(a, text(entry, "Detail")) catch return .{ .ErrorCode = "InvalidParameterException", .ErrorMessage = "Parameter Detail is not valid. Reason: Detail must be valid JSON." };
    const id = try c.uuid(a, io);
    const resources = c.array(entry, "Resources") catch &.{};
    const body = try c.encode(a, .{ .version = "0", .id = id, .@"detail-type" = text(entry, "DetailType"), .source = source, .account = "123456789012", .time = timestamp, .region = "us-east-1", .resources = resources, .detail = detail });
    const event = try c.parse(a, body);
    const prefix = try rulePrefix(a, bus);
    for (try db.keys(a, prefix)) |key| {
        const rule = try c.parse(a, db.get(key).?);
        if (!eq(text(rule, "State"), "ENABLED")) continue;
        const doc = c.parse(a, text(rule, "EventPattern")) catch continue;
        if ((try pattern.issue(a, doc)) == null and pattern.matches(doc, event)) {
            try targets.deliver(db, a, io, try targetKey(a, key), event, body);
        }
    }
    return .{ .EventId = id };
}
fn putEvents(db: *Store, a: A, io: Io, v: V) !Response {
    const entries = c.array(v, "Entries") catch &.{};
    if (entries.len == 0) return targets.fault(a, "ValidationException", "Entries is required.");
    if (entries.len > 10) return targets.fault(a, "TotalEntriesLimitExceededException", "A single call to PutEvents must contain at most 10 entries.");
    var stamps: [10]S = undefined;
    for (entries, 0..) |entry, i| {
        if (text(entry, "Source").len == 0 or text(entry, "DetailType").len == 0 or text(entry, "Detail").len == 0) return targets.fault(a, "ValidationException", try fmt(a, "Entry {d} is missing one of the required members Source, DetailType or Detail.", .{i + 1}));
        stamps[i] = @import("dates.zig").eventTime(a, io, get(entry, "Time")) catch return targets.fault(a, "ValidationException", try fmt(a, "Malformed request body: invalid timestamp {s}", .{try c.encode(a, get(entry, "Time"))}));
    }
    const results = try a.alloc(Result, entries.len);
    var failures: usize = 0;
    for (entries, results, 0..) |entry, *result, i| {
        result.* = try ingest(db, a, io, entry, stamps[i]);
        if (result.ErrorCode != null) failures += 1;
    }
    return c.toJson(a, .{ .Entries = results, .FailedEntryCount = failures });
}

pub fn handle(db: *Store, a: A, target: S, parsed: ?V, io: Io, r: c.Request) !Response {
    const op = std.meta.stringToEnum(Op, target);
    var response = if (r.method != .POST)
        try fault(a, "UnsupportedOperationException", try fmt(a, "HTTP method {s} is not supported.", .{@tagName(r.method)}))
    else if (target.len == 0)
        try fault(a, "MissingActionException", "Request is missing the X-Amz-Target header.")
    else if (op) |action| blk: {
        const v = parsed orelse try c.requestObject(a, r.body);
        var res = try invoke(db, a, action, v, io, !c.starts(r.path, "eventbridge/"));
        switch (action) {
            .PutTargets, .RemoveTargets, .ListTargetsByRule, .PutEvents, .TestEventPattern => {
                res.mime = c.json11;
                return res;
            },
            else => break :blk res,
        }
    } else try fault(a, "UnknownOperationException", "");
    response.mime = if (std.mem.find(u8, r.contentType(), "x-amz-json-1.0") != null) c.json10 else c.json11;
    try response.add(a, "x-amzn-RequestId", try c.uuid(a, io));
    return response;
}
fn invoke(db: *Store, a: A, op: Op, v: V, io: Io, sdk: bool) !Response {
    switch (op) {
        .ListEventBuses => return list(db, a, v, "bus/", true),
        .CreateEventBus => return create(db, a, io, text(v, "Name")),
        .TestEventPattern => return testPattern(a, v, sdk),
        .PutEvents => return putEvents(db, a, io, v),
        else => {},
    }
    if (op == .DeleteEventBus and !validName(text(v, "Name"), 256, true)) return fault(a, "InvalidParameterException", "Parameter Name is not valid.");
    const bus = normalize(text(v, if (op == .DeleteEventBus or op == .DescribeEventBus) "Name" else "EventBusName"));
    const key = try c.join(a, &.{ "bus", bus });
    const data = db.get(key) orelse return fault(a, "ResourceNotFoundException", try fmt(a, "Event bus {s} does not exist.", .{bus}));
    const prefix = try rulePrefix(a, bus);
    switch (op) {
        .DescribeEventBus => return json(a, try c.parse(a, data)),
        .DeleteEventBus => {
            if (eq(bus, "default")) return fault(a, "InvalidOperationException", "The default event bus cannot be deleted.");
            for (try db.keys(a, prefix)) |k| {
                try db.remove(try targetKey(a, k));
                try db.remove(try scheduler.stateKey(a, k));
                try db.remove(k);
            }
            try db.remove(key);
            return c.empty();
        },
        .ListRules => return list(db, a, v, prefix, false),
        .PutTargets, .ListTargetsByRule, .RemoveTargets => {
            const id = text(v, "Rule");
            if (id.len == 0) return targets.fault(a, "ValidationException", "Rule is required.");
            const rule = try std.mem.concat(a, u8, &.{ prefix, id });
            if (db.get(rule) == null) {
                const resource = if (eq(bus, "default")) id else try c.join(a, &.{ bus, id });
                return targets.fault(a, "ResourceNotFoundException", try fmt(a, "Rule arn:aws:events:us-east-1:123456789012:rule/{s} not found.", .{resource}));
            }
            return targets.manage(db, a, try targetKey(a, rule), @tagName(op), v);
        },
        else => {},
    }
    const name = text(v, "Name");
    const rule = try std.mem.concat(a, u8, &.{ prefix, name });
    if (op == .PutRule) return putRule(db, a, io, v, bus, rule);
    var obj = try c.parse(a, db.get(rule) orelse return fault(a, "ResourceNotFoundException", try fmt(a, "Rule {s} does not exist.", .{name})));
    switch (op) {
        .DescribeRule => return json(a, obj),
        .DeleteRule => {
            try db.remove(try targetKey(a, rule));
            try db.remove(try scheduler.stateKey(a, rule));
            try db.remove(rule);
        },
        .DisableRule, .EnableRule => {
            try obj.object.put(a, "State", c.string(if (op == .EnableRule) "ENABLED" else "DISABLED"));
            try db.save(rule, try c.encode(a, obj));
        },
        else => unreachable,
    }
    return c.empty();
}
