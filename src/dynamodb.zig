const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const fmt = c.fmt;
const V = c.V;
const Response = c.Response;
const Store = c.Store;
const eq = c.eq;
const starts = c.starts;
const join = c.join;
const parse = c.parse;
const encode = c.encode;
const field = c.field;
const str = c.str;
const nameOf = c.nameOf;
const array = c.array;
const json = c.json;
const jerr = c.jerr;
const missing = c.missing;
const unknown = c.unknown;
const empty = c.empty;

pub fn handle(db: *Store, a: A, op: S, v: V) !Response {
    const table = try nameOf(v, "TableName");
    if (table.len < 3 or table.len > 255) return error.Invalid;
    const k = try join(a, &.{ "ddb", table });
    if (eq(op, "CreateTable")) {
        if (db.get(k) != null) return jerr(a, "ResourceInUseException");
        const schema = try array(v, "KeySchema");
        var hash: ?S = null;
        var range: ?S = null;
        for (schema) |attr| {
            const t = try str(attr, "KeyType");
            const n = try str(attr, "AttributeName");
            if (eq(t, "HASH") and hash == null) hash = n else if (eq(t, "RANGE") and range == null) range = n else return error.Invalid;
        }
        const keys = [_]S{ hash orelse return error.Invalid, range orelse "" };
        for (keys) |name| {
            if (name.len == 0) continue;
            for (try array(v, "AttributeDefinitions")) |def| {
                if (eq(try str(def, "AttributeName"), name)) break;
            } else return error.Invalid;
        }
        try db.save(k, try encode(a, keys));
        return json(a, .{ .TableDescription = .{ .TableName = table, .TableStatus = "ACTIVE", .KeySchema = schema } });
    }
    const schema = try parse(a, db.get(k) orelse return missing(a));
    const put = eq(op, "PutItem");
    if (!put and !eq(op, "UpdateItem") and !eq(op, "GetItem") and !eq(op, "DeleteItem")) return unknown(a);
    if (v.object.contains("ConditionExpression") or v.object.contains("Expected")) return error.Invalid;
    const item = try field(v, if (put) "Item" else "Key");
    var keys = [_]V{ .null, .null };
    for (schema.array.items, 0..) |name, i| {
        if (name.string.len == 0) continue;
        const val = try field(item, name.string);
        if (val != .object or val.object.count() != 1) return error.Invalid;
        keys[i] = val;
    }
    const id = try join(a, &.{ "item", table, try encode(a, keys) });
    if (eq(op, "UpdateItem")) {
        var updated = if (db.get(id)) |data| try parse(a, data) else item;
        const expr = try str(v, "UpdateExpression");
        const set = starts(expr, "SET ");
        if (!set and !starts(expr, "REMOVE ")) return error.Invalid;
        var fields = std.mem.splitScalar(u8, expr[if (set) @as(usize, 4) else 7..], ',');
        while (fields.next()) |part| {
            var pair = std.mem.splitScalar(u8, part, '=');
            const label = std.mem.trim(u8, pair.first(), " ");
            const attr = if (starts(label, "#")) try str(try field(v, "ExpressionAttributeNames"), label) else label;
            if (attr.len == 0 or std.mem.findAny(u8, attr, ".[] ") != null) return error.Invalid;
            for (schema.array.items) |name| if (eq(attr, name.string)) return error.Invalid;
            if (set) {
                const val = try field(try field(v, "ExpressionAttributeValues"), std.mem.trim(u8, pair.rest(), " "));
                if (val != .object or val.object.count() != 1) return error.Invalid;
                try updated.object.put(a, attr, val);
            } else {
                if (pair.rest().len > 0) return error.Invalid;
                _ = updated.object.swapRemove(attr);
            }
        }
        const rv = str(v, "ReturnValues") catch "NONE";
        if (!eq(rv, "ALL_NEW") and !eq(rv, "NONE")) return error.Invalid;
        try db.save(id, try encode(a, updated));
        return if (eq(rv, "ALL_NEW")) json(a, .{ .Attributes = updated }) else empty();
    }
    if (put) try db.save(id, try encode(a, item)) else if (eq(op, "DeleteItem")) try db.remove(id) else if (db.get(id)) |data| {
        return .{ .mime = "application/x-amz-json-1.0", .body = try fmt(a, "{{\"Item\":{s}}}", .{data}) };
    }
    return empty();
}
