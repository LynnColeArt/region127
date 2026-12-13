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
fn operatorIssue(a: c.A, op: Op, spec: V, siblings: usize, depth: usize) anyerror!?S {
    switch (op) {
        .exists => {
            if (siblings != 1) return "the exists operator must be the only operator on its field";
            if (spec != .bool) return "the exists operator requires a boolean value";
        },
        .prefix, .suffix, .wildcard, .equalIgnoreCase => {
            if (spec != .string) return try c.fmt(a, "the {s} operator requires a string value", .{@tagName(op)});
        },
        .numeric => {
            if (spec != .array or (spec.array.items.len != 2 and spec.array.items.len != 4)) return "the numeric operator requires one or two operator/value pairs";
            const items = spec.array.items;
            var i: usize = 0;
            while (i < items.len) : (i += 2) {
                if (items[i] != .string or numericCompare(0, items[i].string, 0) == null) return "the numeric operator requires a comparison operator (=, <, <=, >, >=)";
                _ = c.asFloat(items[i + 1]) catch return "the numeric operator requires a numeric operand";
            }
        },
        .@"anything-but" => {
            const items: []const V = if (spec == .array) spec.array.items else &.{spec};
            if (items.len == 0) return "the anything-but operator requires a non-empty value";
            for (items) |item| if (item == .object and (item.object.count() != 1 or c.get(item, "prefix") != .string)) return "the anything-but operator only supports prefix objects";
        },
        .@"$or" => {
            if (spec != .array or spec.array.items.len == 0) return "the $or operator requires a non-empty array of pattern objects";
            for (spec.array.items) |item| {
                if (item != .object) return "every $or operand must be a pattern object";
                if (try nodeIssue(a, item, depth + 1)) |reason| return reason;
            }
        },
    }
    return null;
}
fn nodeIssue(a: c.A, node: V, depth: usize) anyerror!?S {
    if (node == .array) {
        if (node.array.items.len == 0) return "arrays in an event pattern may not be empty";
        for (node.array.items) |item| if (try nodeIssue(a, item, depth + 1)) |reason| return reason;
    }
    if (node == .object) {
        if (depth > 10) return "pattern nesting is too deep";
        if (depth != 1 and node.object.count() == 0) return "match objects must contain at least one field";
        var it = node.object.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            const spec = entry.value_ptr.*;
            if (std.meta.stringToEnum(Op, name)) |op| {
                if (try operatorIssue(a, op, spec, node.object.count(), depth)) |reason| return reason;
            } else {
                if (depth == 1 and !topField(name)) return try c.fmt(a, "field '{s}' is not a valid top level field", .{name});
                if (try nodeIssue(a, spec, depth + 1)) |reason| return reason;
            }
        }
    }
    return null;
}
pub fn issue(a: c.A, root: V) !?S {
    if (root != .object) return "pattern is not a valid JSON object";
    return nodeIssue(a, root, 1);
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
pub fn ruleIssue(a: c.A, root: V) !?S {
    if (root == .null) return "Pattern must be a JSON object.";
    if (root != .object) return "Pattern must be valid JSON.";
    var it = root.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (eq(name, "detail")) {
            if (val != .object) return "Value for key [detail] must be an object.";
            if (!validDetail(val)) return "Invalid detail pattern.";
        } else {
            if (!topField(name) or eq(name, "version")) return try c.fmt(a, "Unrecognized key [{s}]", .{name});
            if (val != .array) return try c.fmt(a, "Value for key [{s}] must be an array of strings.", .{name});
            if (val.array.items.len == 0) return "Value array can not be empty.";
            for (val.array.items) |item| {
                if (item != .string) return try c.fmt(a, "Value for key [{s}] must be an array of strings.", .{name});
                if (item.string.len == 0) return "Empty strings are not allowed.";
            }
        }
    }
    return null;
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
                .equalIgnoreCase => @import("fold.zig").equal(spec.string, val.string),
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
