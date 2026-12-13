//! EventBridge pattern validation and evaluation. A missing field is
//! represented by a null optional, distinct from a present JSON null.
const std = @import("std");
const c = @import("core.zig");
const V = c.V;
const S = c.S;
const eq = c.eq;
const Op = enum { prefix, suffix, wildcard, equalIgnoreCase, numeric, exists, @"anything-but", @"$or" };

fn topField(name: S) bool {
    for ([_]S{ "id", "region", "account", "source", "time", "detail-type", "resources", "detail", "version" }) |field| if (eq(name, field)) return true;
    return false;
}
pub fn numericCompare(x: f64, op: S, y: f64) ?bool {
    if (eq(op, "=")) return x == y;
    if (eq(op, "<")) return x < y;
    if (eq(op, "<=")) return x <= y;
    if (eq(op, ">")) return x > y;
    if (eq(op, ">=")) return x >= y;
    return null;
}
fn validOperator(op: Op, spec: V, siblings: usize, depth: usize) bool {
    switch (op) {
        .exists => return spec == .bool and siblings == 1,
        .prefix, .suffix, .wildcard, .equalIgnoreCase => return spec == .string,
        .numeric => {
            if (spec != .array) return false;
            const items = spec.array.items;
            if (items.len != 2 and items.len != 4) return false;
            var i: usize = 0;
            while (i < items.len) : (i += 2) {
                if (items[i] != .string or numericCompare(0, items[i].string, 0) == null) return false;
                _ = c.asFloat(items[i + 1]) catch return false;
            }
        },
        .@"anything-but" => {
            const single = [_]V{spec};
            const items: []const V = if (spec == .array) spec.array.items else &single;
            if (items.len == 0) return false;
            for (items) |item| if (item == .object and (item.object.count() != 1 or c.get(item, "prefix") != .string)) return false;
        },
        .@"$or" => {
            if (spec != .array or spec.array.items.len == 0) return false;
            for (spec.array.items) |item| if (item != .object or !validNode(item, depth + 1)) return false;
        },
    }
    return true;
}
fn validNode(node: V, depth: usize) bool {
    if (node == .array) {
        if (node.array.items.len == 0) return false;
        for (node.array.items) |item| if (!validNode(item, depth + 1)) return false;
    }
    if (node == .object) {
        if (depth > 10 or (depth != 1 and node.object.count() == 0)) return false;
        var it = node.object.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            const spec = entry.value_ptr.*;
            if (std.meta.stringToEnum(Op, name)) |op| {
                if (!validOperator(op, spec, node.object.count(), depth)) return false;
            } else {
                if (depth == 1 and !topField(name)) return false;
                if (!validNode(spec, depth + 1)) return false;
            }
        }
    }
    return true;
}
pub fn valid(root: V) bool {
    return root == .object and validNode(root, 1);
}

fn validDetail(v: V) bool {
    switch (v) {
        .string => return v.string.len != 0,
        .array => for (v.array.items) |item| {
            if (item == .string and item.string.len == 0) return false;
        },
        .object => for (v.object.values()) |item| {
            if (!validDetail(item)) return false;
        },
        .null => return false,
        else => {},
    }
    return true;
}
/// PutRule applies a narrower shape check than TestEventPattern in Flocigo.
pub fn validRule(root: V) bool {
    if (root != .object) return false;
    var it = root.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (eq(name, "detail")) {
            if (val != .object or !validDetail(val)) return false;
        } else {
            if (!topField(name) or eq(name, "version") or val != .array or val.array.items.len == 0) return false;
            for (val.array.items) |item| if (item != .string or item.string.len == 0) return false;
        }
    }
    return true;
}
fn scalar(p: V, v: V) bool {
    return switch (p) {
        .string => v == .string and eq(p.string, v.string),
        .integer, .float => (c.asFloat(p) catch return false) == (c.asFloat(v) catch return false),
        .bool => v == .bool and p.bool == v.bool,
        .null => v == .null,
        else => false,
    };
}
fn advance(s: S, i: usize) usize {
    const width = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    return @min(s.len, i + width);
}
/// Iterative wildcard matching with one backtracking position per star.
fn wildcard(pattern: S, value: S) bool {
    var p: usize = 0;
    var i: usize = 0;
    var star: ?usize = null;
    var retry: usize = 0;
    while (i < value.len) {
        if (p < pattern.len) {
            if (pattern[p] == '*') {
                p += 1;
                star = p;
                retry = i;
                continue;
            }
            if (pattern[p] == '?' and value[i] != '\n') {
                p += 1;
                i = advance(value, i);
                continue;
            }
            const literal = if (pattern[p] == '\\' and p + 1 < pattern.len) p + 1 else p;
            if (pattern[literal] == value[i]) {
                p = literal + 1;
                i += 1;
                continue;
            }
        }
        p = star orelse return false;
        if (retry >= value.len or value[retry] == '\n') return false;
        retry = advance(value, retry);
        i = retry;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}
fn testOperator(op: Op, spec: V, event: ?V) bool {
    if (op == .exists) return spec == .bool and spec.bool == (event != null);
    const val = event orelse return false;
    switch (op) {
        .numeric => {
            const x = c.asFloat(val) catch return false;
            if (spec != .array) return false;
            const items = spec.array.items;
            if (items.len != 2 and items.len != 4) return false;
            var i: usize = 0;
            while (i < items.len) : (i += 2) {
                if (items[i] != .string) return false;
                const y = c.asFloat(items[i + 1]) catch return false;
                if (!(numericCompare(x, items[i].string, y) orelse false)) return false;
            }
            return true;
        },
        .@"$or" => return matches(spec, val),
        .@"anything-but" => return !matches(spec, val),
        .prefix, .suffix, .wildcard, .equalIgnoreCase => {
            if (spec != .string or val != .string) return false;
            return switch (op) {
                .prefix => c.starts(val.string, spec.string),
                .suffix => std.mem.endsWith(u8, val.string, spec.string),
                .wildcard => wildcard(spec.string, val.string),
                .equalIgnoreCase => std.ascii.eqlIgnoreCase(spec.string, val.string),
                else => unreachable,
            };
        },
        .exists => unreachable,
    }
}
pub fn matches(pattern: V, event: ?V) bool {
    switch (pattern) {
        .array => {
            if (event == null) return false;
            for (pattern.array.items) |alt| if (matches(alt, event)) return true;
            return false;
        },
        .object => {
            var it = pattern.object.iterator();
            while (it.next()) |entry| {
                const name = entry.key_ptr.*;
                const spec = entry.value_ptr.*;
                if (std.meta.stringToEnum(Op, name)) |op| {
                    if (!testOperator(op, spec, event)) return false;
                } else {
                    const child = if (event != null and event.? == .object) event.?.object.get(name) else null;
                    if (!matches(spec, child)) return false;
                }
            }
            return true;
        },
        else => return scalar(pattern, event orelse return false),
    }
}

test "escaped wildcard literals, UTF-8 and backtracking" {
    try std.testing.expect(wildcard("a*?c", "abbbc"));
    try std.testing.expect(wildcard("a\\*?", "a*é"));
    try std.testing.expect(!wildcard("a\\*?", "abc"));
    try std.testing.expect(!wildcard("a*b", "abx"));
}
