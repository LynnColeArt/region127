const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const fmt = c.fmt;
const V = c.V;
const Response = c.Response;
const Store = c.Store;
const eq = c.eq;
const join = c.join;
const parse = c.parse;
const encode = c.encode;
const nameOf = c.nameOf;
const json = c.json;
const jerr = c.jerr;
const missing = c.missing;
const unknown = c.unknown;
const empty = c.empty;
const list = c.list;

pub fn handle(db: *Store, a: A, op: S, v: V) !Response {
    if (eq(op, "ListEventBuses")) return json(a, .{ .EventBuses = try list(db, a, "bus/") });
    const bus = if (std.mem.endsWith(u8, op, "EventBus")) try nameOf(v, "Name") else if (v == .object and v.object.contains("EventBusName")) try nameOf(v, "EventBusName") else "default";
    const key = try join(a, &.{ "bus", bus });
    const prefix = try join(a, &.{ "rule", bus, "" });
    if (eq(op, "CreateEventBus")) {
        if (db.get(key) != null) return jerr(a, "ResourceAlreadyExistsException");
        const arn = try fmt(a, "arn:aws:events:us-east-1:123456789012:event-bus/{s}", .{bus});
        try db.save(key, try encode(a, .{ .Name = bus, .Arn = arn }));
        return json(a, .{ .EventBusArn = arn });
    }
    const data = db.get(key) orelse return missing(a);
    if (eq(op, "DescribeEventBus")) return json(a, try parse(a, data));
    if (eq(op, "DeleteEventBus")) {
        if (eq(bus, "default") or (try db.keys(a, prefix)).len > 0) return error.Invalid;
        try db.remove(key);
        return empty();
    }
    if (eq(op, "ListRules")) return json(a, .{ .Rules = try list(db, a, prefix) });
    const name = try nameOf(v, "Name");
    const rule = try std.mem.concat(a, u8, &.{ prefix, name });
    if (eq(op, "PutRule")) {
        var obj = v;
        const id = if (eq(bus, "default")) name else try join(a, &.{ bus, name });
        const arn = try fmt(a, "arn:aws:events:us-east-1:123456789012:rule/{s}", .{id});
        try obj.object.put(a, "Arn", .{ .string = arn });
        if (!obj.object.contains("State")) try obj.object.put(a, "State", .{ .string = "ENABLED" });
        try db.save(rule, try encode(a, obj));
        return json(a, .{ .RuleArn = arn });
    }
    var obj = try parse(a, db.get(rule) orelse return missing(a));
    if (eq(op, "DescribeRule")) return json(a, obj);
    if (eq(op, "DeleteRule")) try db.remove(rule) else if (eq(op, "DisableRule") or eq(op, "EnableRule")) {
        try obj.object.put(a, "State", .{ .string = if (eq(op, "EnableRule")) "ENABLED" else "DISABLED" });
        try db.save(rule, try encode(a, obj));
    } else return unknown(a);
    return empty();
}
