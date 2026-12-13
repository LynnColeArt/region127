// SNS filters are ANDed across fields, ORed within one field. A missing
// property differs from a property that is present with a null value.
const std = @import("std");
const c = @import("core.zig");
const Attribute = @import("sqs_input.zig").Attribute;
const compare = @import("event_pattern.zig").numericCompare;
const A = c.A;
const S = c.S;
const V = c.V;
const eq = c.eq;
const Policy = @This();

rules: V = .null,

fn valid(spec: V, depth: usize) bool {
    if (depth > 16) return false;
    switch (spec) {
        .array => {
            if (spec.array.items.len == 0) return false;
            for (spec.array.items) |nested| if (!valid(nested, depth + 1)) return false;
            return true;
        },
        .string, .integer, .float => return true,
        .object => {
            if (spec.object.count() != 1) return false;
            const op = spec.object.keys()[0];
            const arg = spec.object.values()[0];
            if (eq(op, "exists")) return arg == .bool;
            if (eq(op, "anything-but")) return valid(arg, depth + 1);
            if (eq(op, "prefix") or eq(op, "suffix")) {
                if (arg == .string) return true;
                if (arg != .array or arg.array.items.len == 0) return false;
                for (arg.array.items) |part| if (part != .string) return false;
                return true;
            }
            if (!eq(op, "numeric") or arg != .array) return false;
            const pairs = arg.array.items;
            if (pairs.len != 2 and pairs.len != 4) return false;
            var i: usize = 0;
            while (i < pairs.len) : (i += 2) {
                if (pairs[i] != .string or compare(0, pairs[i].string, 0) == null) return false;
                _ = c.asFloat(pairs[i + 1]) catch return false;
            }
            return true;
        },
        else => return false,
    }
}

pub fn parse(a: A, raw: S) !Policy {
    if (std.mem.trim(u8, raw, " \n\t\r").len == 0) return .{};
    if (raw.len > 256 * 1024) return error.InvalidFilterPolicy;
    const rules = c.parse(a, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidFilterPolicy,
    };
    if (rules != .object) return error.InvalidFilterPolicy;
    for (rules.object.values()) |spec| if (!valid(spec, 0)) return error.InvalidFilterPolicy;
    return .{ .rules = rules };
}
pub fn empty(self: Policy) bool {
    return self.rules == .null or (self.rules == .object and self.rules.object.count() == 0);
}

const Candidate = struct {
    text: S,
    number: ?f64 = null,

    fn attribute(attr: Attribute) Candidate {
        if (eq(attr.transport(), "Number")) {
            const value = std.mem.trim(u8, attr.value, " \t\r\n");
            const number = std.fmt.parseFloat(f64, value) catch return .{ .text = value };
            if (std.math.isFinite(number)) return .{ .text = value, .number = number };
        }
        return .{ .text = attr.value };
    }
    fn flatten(a: A, list: *std.ArrayList(Candidate), body: V) !void {
        switch (body) {
            .null => {},
            .string => try list.append(a, .{ .text = body.string }),
            .array => for (body.array.items) |part| try flatten(a, list, part),
            .integer, .float => {
                const n = try c.asFloat(body);
                try list.append(a, .{ .text = try c.fmt(a, "{d}", .{n}), .number = n });
            },
            else => try list.append(a, .{ .text = try c.encode(a, body) }),
        }
    }
};
fn matches(spec: V, vals: []const Candidate, present: bool) bool {
    switch (spec) {
        .array => for (spec.array.items) |child| {
            if (matches(child, vals, present)) return true;
        },
        .string => for (vals) |v| {
            if (v.number == null and eq(v.text, spec.string)) return true;
        },
        .integer, .float => for (vals) |v| {
            if (v.number == (c.asFloat(spec) catch return false)) return true;
        },
        .object => {
            const op = spec.object.keys()[0];
            const arg = spec.object.values()[0];
            if (eq(op, "exists")) return arg.bool == present;
            if (eq(op, "anything-but")) {
                if (!present) return false;
                for (vals) |v| if (matches(arg, &.{v}, true)) return false;
                return true;
            }
            if (eq(op, "numeric")) {
                const pairs = arg.array.items;
                for (vals) |v| {
                    const n = v.number orelse continue;
                    var i: usize = 0;
                    while (i < pairs.len) : (i += 2) {
                        if (!(compare(n, pairs[i].string, c.asFloat(pairs[i + 1]) catch return false) orelse false)) break;
                    } else return true;
                }
                return false;
            }
            const pieces: []const V = if (arg == .array) arg.array.items else &.{arg};
            for (pieces) |part| {
                for (vals) |v| {
                    if (if (eq(op, "prefix")) c.starts(v.text, part.string) else std.mem.endsWith(u8, v.text, part.string)) return true;
                }
            }
        },
        else => {},
    }
    return false;
}

pub fn matchAttributes(self: Policy, attrs: []const Attribute) bool {
    if (self.empty()) return true;
    if (self.rules != .object) return false;
    var it = self.rules.object.iterator();
    while (it.next()) |rule| {
        if (!valid(rule.value_ptr.*, 0)) return false;
        var candidate: [1]Candidate = undefined;
        const present = for (attrs) |attr| {
            if (eq(attr.name, rule.key_ptr.*)) {
                candidate[0] = Candidate.attribute(attr);
                break true;
            }
        } else false;
        if (!matches(rule.value_ptr.*, candidate[0..@intFromBool(present)], present)) return false;
    }
    return true;
}

pub fn matchBody(self: Policy, a: A, raw: S) !bool {
    if (self.empty()) return true;
    if (self.rules != .object) return false;
    const doc = c.parse(a, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    if (doc != .object) return false;
    var it = self.rules.object.iterator();
    while (it.next()) |rule| {
        if (!valid(rule.value_ptr.*, 0)) return false;
        const field = doc.object.get(rule.key_ptr.*);
        var vals: std.ArrayList(Candidate) = .empty;
        if (field) |v| try Candidate.flatten(a, &vals, v);
        if (!matches(rule.value_ptr.*, vals.items, field != null)) return false;
    }
    return true;
}

test "SNS policy operators, numeric types, body arrays and missing values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const policy = try parse(a,
        \\{"region":["west",{"prefix":["eu-","ca-"]}],"price":[{"numeric":[">",1,"<=",4]}],"other":{"exists":false}}
    );
    var attrs = [_]Attribute{
        .{ .name = "region", .kind = "String", .value = "ca-east" },
        .{ .name = "price", .kind = "Number.usd", .value = "4" },
    };
    try std.testing.expect(policy.matchAttributes(&attrs));
    attrs[1].kind = "String";
    try std.testing.expect(!policy.matchAttributes(&attrs));
    try std.testing.expect(try policy.matchBody(a,
        \\{"region":["bad",["west"]],"price":2}
    ));
    try std.testing.expect(!try policy.matchBody(a,
        \\{"region":"west","price":2,"other":null}
    ));
    try std.testing.expect(!try policy.matchBody(a, "invalid"));
    const deny = try parse(a,
        \\{"names":[{"anything-but":[{"suffix":"-dev"},"staging"]}]}
    );
    try std.testing.expect(!try deny.matchBody(a,
        \\{"names":["live","x-dev"]}
    ));
    try std.testing.expect(try deny.matchBody(a,
        \\{"names":"live"}
    ));
    for ([_]S{ "[]", "{\"q\":[]}", "{\"q\":[true]}", "{\"q\":{\"prefix\":1}}", "{\"q\":{\"numeric\":[\"!\",3]}}", "{\"q\":{\"unknown\":1}}" }) |raw| {
        try std.testing.expectError(error.InvalidFilterPolicy, parse(a, raw));
    }
}
