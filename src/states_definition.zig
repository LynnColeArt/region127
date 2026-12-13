//! Flocigo decodes definitions into typed Go structs. Only the trailing-slash
//! API projects onto those structs. SDK callers retain the original document.
const std = @import("std");
const c = @import("core.zig");
const V = c.V;
const S = c.S;
const A = c.A;
const Kind = enum { definition, state, choice, retry, handler };

pub fn view(a: A, raw: V) !V {
    return project(a, raw, .definition);
}

fn children(a: A, out: *V, source: V, name: S, kind: Kind) error{OutOfMemory}!void {
    const entries = c.array(source, name) catch return;
    if (entries.len == 0) return;
    var list = V{ .array = .init(a) };
    for (entries) |value| try list.array.append(try project(a, value, kind));
    try out.object.put(a, name, list);
}

fn strings(a: A, out: *V, source: V, names: []const S) !void {
    for (names) |key| {
        const s = c.text(source, key);
        if (s.len != 0) try out.object.put(a, key, c.string(s));
    }
}

fn numbers(a: A, out: *V, source: V, names: []const S) !void {
    for (names) |key| {
        const n = c.get(source, key);
        if ((c.asFloat(n) catch 0) != 0) try out.object.put(a, key, n);
    }
}

// The source is bounded by the JSON parser's depth and token limits. Every
// recursive call descends into a child. Do not follow graph transitions here.
fn project(a: A, raw: V, kind: Kind) error{OutOfMemory}!V {
    var out = c.object();
    switch (kind) {
        .definition => {
            try strings(a, &out, raw, &.{ "StartAt", "Comment" });
            try numbers(a, &out, raw, &.{"TimeoutSeconds"});
            const states = c.get(raw, "States");
            var filtered: V = .null;
            if (states == .object) {
                filtered = c.object();
                var it = states.object.iterator();
                while (it.next()) |entry| {
                    try filtered.object.put(a, entry.key_ptr.*, try project(a, entry.value_ptr.*, .state));
                }
            }
            try out.object.put(a, "States", filtered);
        },
        .state => {
            try out.object.put(a, "Type", c.string(c.text(raw, "Type")));
            try strings(a, &out, raw, &.{ "Next", "ResultPath", "Cause", "Error", "Default", "ItemsPath", "Resource", "SecondsPath" });
            try numbers(a, &out, raw, &.{"Seconds"});
            if (c.boolean(raw, "End")) try out.object.put(a, "End", .{ .bool = true });
            const result = c.get(raw, "Result");
            if (result != .null) try out.object.put(a, "Result", result);
            const params = c.get(raw, "Parameters");
            if (params == .object and params.object.count() != 0) try out.object.put(a, "Parameters", params);
            const iterator = c.get(raw, "Iterator");
            if (iterator == .object) try out.object.put(a, "Iterator", try project(a, iterator, .definition));
            try children(a, &out, raw, "Choices", .choice);
            try children(a, &out, raw, "Branches", .definition);
            try children(a, &out, raw, "Retry", .retry);
            try children(a, &out, raw, "Catch", .handler);
        },
        .choice => {
            try strings(a, &out, raw, &.{ "Variable", "EqualsPath", "GreaterThanPath", "LessThanPath", "Next" });
            for ([_]S{ "Equals", "GreaterThan", "LessThan" }) |key| {
                const value = c.get(raw, key);
                if (value != .null) try out.object.put(a, key, value);
            }
            for ([_]S{ "IsBoolean", "IsString", "IsNumeric", "IsNull" }) |key| {
                if (c.boolean(raw, key)) try out.object.put(a, key, .{ .bool = true });
            }
            try children(a, &out, raw, "And", .choice);
            try children(a, &out, raw, "Or", .choice);
            const negated = c.get(raw, "Not");
            if (negated == .object) try out.object.put(a, "Not", try project(a, negated, .choice));
        },
        .retry, .handler => {
            const errors = c.get(raw, "ErrorEquals");
            try out.object.put(a, "ErrorEquals", if (errors == .array) errors else .null);
            if (kind == .retry) {
                try numbers(a, &out, raw, &.{ "IntervalSeconds", "MaxAttempts", "BackoffRate" });
            } else {
                try strings(a, &out, raw, &.{"ResultPath"});
                try out.object.put(a, "Next", c.string(c.text(raw, "Next")));
            }
        },
    }
    return out;
}
