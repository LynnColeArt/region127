// Only a missing attribute uses V.null. An explicit DynamoDB null is
// {"NULL":true}, and participates in condition, map and list comparisons.
const std = @import("std");
const c = @import("core.zig");
const Decimal = @import("ddb_decimal.zig");
const A = c.A;
const V = c.V;
const S = c.S;
const Order = std.math.Order;
const eq = c.eq;
pub const Kind = enum {
    S,
    N,
    B,
    SS,
    NS,
    BS,
    BOOL,
    NULL,
    L,
    M,
    pub fn scalar(k: Kind) bool {
        return k == .S or k == .N or k == .B;
    }
    pub fn member(k: Kind) ?Kind {
        return switch (k) {
            .SS => .S,
            .NS => .N,
            .BS => .B,
            else => null,
        };
    }
};
pub const max_item = 400 * 1024;
pub fn kind(attr: V) !Kind {
    if (attr != .object or attr.object.count() != 1) return error.InvalidAttribute;
    return std.meta.stringToEnum(Kind, attr.object.keys()[0]) orelse error.InvalidAttribute;
}
pub fn wrap(a: A, k: Kind, v: V) !V {
    var result = c.object();
    try result.object.put(a, @tagName(k), v);
    return result;
}
pub fn list(a: A) V {
    return .{ .array = .init(a) };
}
pub fn canonical(a: A, k: Kind, s: S) !S {
    return switch (k) {
        .S => s,
        .B => try c.unbase64(a, s),
        .N => try (try Decimal.parse(s)).formatNumber(a),
        else => error.InvalidAttribute,
    };
}

fn charge(left: *usize, amount: usize) !void {
    if (left.* < amount) return error.ItemTooLarge;
    left.* -= amount;
}
fn checkMap(a: A, map: V, left: *usize, depth: usize) anyerror!void {
    if (map != .object) return error.InvalidAttribute;
    var it = map.object.iterator();
    while (it.next()) |pair| {
        const name = pair.key_ptr.*;
        if (name.len == 0 or name.len > 65535) return error.InvalidAttribute;
        try charge(left, name.len);
        try check(a, pair.value_ptr.*, left, depth);
    }
}
fn check(a: A, attr: V, left: *usize, depth: usize) anyerror!void {
    if (depth > 30) return error.InvalidAttribute;
    const k = try kind(attr);
    const v = attr.object.values()[0];
    try charge(left, 1);
    switch (k) {
        .S, .B, .N => {
            if (v != .string) return error.InvalidAttribute;
            const bytes = try canonical(a, k, v.string);
            try charge(left, bytes.len);
        },
        .BOOL, .NULL => if (v != .bool or (k == .NULL and !v.bool)) return error.InvalidAttribute,
        .L => {
            if (v != .array) return error.InvalidAttribute;
            for (v.array.items) |child| try check(a, child, left, depth + 1);
        },
        .M => try checkMap(a, v, left, depth + 1),
        .SS, .NS, .BS => {
            if (v != .array) return error.InvalidAttribute;
            if (v.array.items.len == 0) return switch (k) {
                .SS => error.EmptyStringSet,
                .BS => error.EmptyBinarySet,
                .NS => error.EmptyNumberSet,
                else => unreachable,
            };
            var seen = std.StringHashMap(void).init(a);
            for (v.array.items) |el| {
                if (el != .string) return error.InvalidAttribute;
                const id = try canonical(a, k.member().?, el.string);
                try charge(left, id.len + 1);
                if ((try seen.getOrPut(id)).found_existing) return error.InvalidAttribute;
            }
        },
    }
}
pub fn validate(a: A, attr: V) !void {
    var left: usize = max_item;
    try check(a, attr, &left, 0);
}
pub fn validateItem(a: A, item: V) !void {
    var left: usize = max_item;
    try checkMap(a, item, &left, 0);
}
pub fn key(a: A, attr: V, expected: ?Kind, max: usize) !V {
    const k = try kind(attr);
    if (!k.scalar() or (expected != null and expected.? != k)) return error.InvalidKey;
    const bytes = try c.str(attr, @tagName(k));
    const id = try canonical(a, k, bytes);
    if (id.len == 0 or id.len > max) return error.InvalidKey;
    return if (k == .N) wrap(a, .N, c.string(id)) else attr;
}

// Base64 uses a non-lexicographic alphabet. Ordering the six-bit groups,
// ignoring padding, preserves raw byte order for validated, canonical input.
fn rank(ch: u8) u8 {
    return switch (ch) {
        'A'...'Z' => ch - 'A' + 1,
        'a'...'z' => ch - 'a' + 27,
        '0'...'9' => ch - '0' + 53,
        '+' => 63,
        '/' => 64,
        else => 0,
    };
}
pub fn scalarOrder(k: Kind, x: S, y: S) !Order {
    switch (k) {
        .S => return std.mem.order(u8, x, y),
        .N => return (try Decimal.parse(x)).order(try Decimal.parse(y)),
        .B => {
            for (0..@min(x.len, y.len)) |i| {
                const cmp = std.math.order(rank(x[i]), rank(y[i]));
                if (cmp != .eq) return cmp;
            }
            return std.math.order(x.len, y.len);
        },
        else => return error.InvalidAttribute,
    }
}
pub fn compare(x: V, y: V) !?Order {
    if (x == .null or y == .null) return null;
    const k = try kind(x);
    if (k != try kind(y) or !k.scalar()) return null;
    const xx = x.object.values()[0];
    const yy = y.object.values()[0];
    if (xx != .string or yy != .string) return error.InvalidAttribute;
    return try scalarOrder(k, xx.string, yy.string);
}
fn indexSet(a: A, k: Kind, members: []const V) !std.StringHashMap(void) {
    var ids = std.StringHashMap(void).init(a);
    for (members) |value| {
        if (value != .string) return error.InvalidAttribute;
        try ids.put(try canonical(a, k, value.string), {});
    }
    return ids;
}
pub fn equal(a: A, x: V, y: V) anyerror!bool {
    if (x == .null or y == .null) return false;
    const k = try kind(x);
    if (k != try kind(y)) return false;
    const xx = x.object.values()[0];
    const yy = y.object.values()[0];
    switch (k) {
        .S, .N, .B => return (try compare(x, y)) == .eq,
        .BOOL, .NULL => return xx == .bool and yy == .bool and xx.bool == yy.bool,
        .M => {
            if (xx != .object or yy != .object or xx.object.count() != yy.object.count()) return false;
            var it = xx.object.iterator();
            while (it.next()) |p| if (!try equal(a, p.value_ptr.*, c.get(yy, p.key_ptr.*))) return false;
        },
        .L => {
            if (xx != .array or yy != .array or xx.array.items.len != yy.array.items.len) return false;
            for (xx.array.items, yy.array.items) |u, v| if (!try equal(a, u, v)) return false;
        },
        .SS, .NS, .BS => {
            if (xx != .array or yy != .array or xx.array.items.len != yy.array.items.len) return false;
            const ids = try indexSet(a, k.member().?, xx.array.items);
            for (yy.array.items) |v| if (v != .string or !ids.contains(try canonical(a, k.member().?, v.string))) return false;
        },
    }
    return true;
}
pub fn contains(a: A, x: V, y: V, prefix: bool) !bool {
    if (x == .null or y == .null) return false;
    const k = try kind(x);
    const other = try kind(y);
    const xx = x.object.values()[0];
    const yy = y.object.values()[0];
    if (k == .S or k == .B) {
        if (other != k or xx != .string or yy != .string) return false;
        const haystack = try canonical(a, k, xx.string);
        const needle = try canonical(a, k, yy.string);
        return if (prefix) c.starts(haystack, needle) else std.mem.find(u8, haystack, needle) != null;
    }
    if (prefix or xx != .array) return false;
    if (k == .L) {
        for (xx.array.items) |member| if (try equal(a, member, y)) return true;
    } else if (k.member() == other and yy == .string) {
        for (xx.array.items) |member| if (member == .string and try scalarOrder(other, member.string, yy.string) == .eq) return true;
    }
    return false;
}
pub fn size(a: A, x: V) !V {
    if (x == .null) return .null;
    const k = try kind(x);
    const v = x.object.values()[0];
    const n = switch (v) {
        .string => if (k == .N) return error.InvalidAttribute else (try canonical(a, k, v.string)).len,
        .array => v.array.items.len,
        .object => v.object.count(),
        else => return error.InvalidAttribute,
    };
    return wrap(a, .N, c.string(try c.fmt(a, "{d}", .{n})));
}
pub fn arithmetic(a: A, x: V, y: V, subtract: bool) !V {
    const lhs = try Decimal.parse(try c.str(x, "N"));
    const rhs = try Decimal.parse(try c.str(y, "N"));
    const result = try lhs.add(rhs, subtract);
    return wrap(a, .N, c.string(try result.formatNumber(a)));
}
pub fn modify(a: A, x: V, y: V, remove: bool) !V {
    const k = try kind(y);
    if (x != .null and try kind(x) != k) return error.InvalidAttribute;
    if (k == .N and !remove) return if (x == .null) y else try arithmetic(a, x, y, false);
    const scalar = k.member() orelse return error.InvalidAttribute;
    if (x == .null) return if (remove) .null else y;
    const old = try c.array(x, @tagName(k));
    const diff = try c.array(y, @tagName(k));
    const ids = try indexSet(a, scalar, if (remove) diff else old);
    var result = list(a);
    if (!remove) try result.array.appendSlice(old);
    for (if (remove) old else diff) |el| {
        if (el != .string) return error.InvalidAttribute;
        if (!ids.contains(try canonical(a, scalar, el.string))) try result.array.append(el);
    }
    if (result.array.items.len == 0) return .null;
    return wrap(a, k, result);
}

test "set identity, binary order, null and empty values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try c.from(a, .{ .NS = .{ "2", "-1", "0.1" } });
    const y = try c.from(a, .{ .NS = .{ "1e-1", "2.00", "-1" } });
    try validate(a, x);
    try std.testing.expect(try equal(a, x, y));
    try std.testing.expect((try modify(a, x, y, true)) == .null);
    try std.testing.expectError(error.InvalidAttribute, validate(a, try c.from(a, .{ .NS = .{ "1", "1.0" } })));
    try std.testing.expect(try compare(try c.from(a, .{ .B = "/w==" }), try c.from(a, .{ .B = "AA==" })) == .gt);
    try std.testing.expect(try equal(a, try c.from(a, .{ .S = "" }), try c.from(a, .{ .S = "" })));
    try std.testing.expect(!try equal(a, .null, try c.from(a, .{ .NULL = true })));
}
