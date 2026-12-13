// Compile a condition once per request. Postfix evaluation bounds the native
// stack even when a filter contains many consecutive AND/OR expressions.
const std = @import("std");
const c = @import("core.zig");
const val = @import("ddb_value.zig");
const paths = @import("ddb_path.zig");
const Parser = paths.Parser;
const V = c.V;
const A = c.A;
const S = c.S;
const eq = c.eq;
const Condition = @This();

const Operator = enum {
    EQ,
    NE,
    LT,
    GT,
    LE,
    GE,
    BETWEEN,
    IN,
    BEGINS_WITH,
    CONTAINS,
    NOT_CONTAINS,
    NULL,
    NOT_NULL,
    ATTRIBUTE_TYPE,
    fn count(self: Operator, n: usize) !void {
        const ok = switch (self) {
            .NULL, .NOT_NULL => n == 0,
            .BETWEEN => n == 2,
            .IN => n > 0 and n <= 100,
            else => n == 1,
        };
        if (!ok) return error.InvalidExpression;
    }
};

const Operand = struct {
    path: paths.Path = &.{},
    value: V = .null,
    size: bool = false,
    fn read(p: *Parser) !Operand {
        if (c.starts(p.token, ":")) return .{ .value = try p.value() };
        if (p.function("size")) {
            _ = p.advance();
            try p.expect("(");
            const path = try p.path();
            try p.expect(")");
            return .{ .path = path, .size = true };
        }
        return .{ .path = try p.path() };
    }
    fn get(self: Operand, a: A, item: V) !V {
        if (self.path.len == 0) return self.value;
        const v = paths.lookup(item, self.path);
        return if (self.size) val.size(a, v) else v;
    }
    fn isKey(self: Operand, names: [2]S) bool {
        return self.path.len != 0 and (eq(self.path[0].name, names[0]) or eq(self.path[0].name, names[1]));
    }
};

const Check = struct {
    op: Operator,
    lhs: Operand,
    rhs: []const Operand = &.{},

    fn eval(self: Check, a: A, item: V) !bool {
        const x = try self.lhs.get(a, item);
        if (self.op == .NULL) return x == .null;
        if (self.op == .NOT_NULL) return x != .null;
        if (x == .null) return false;
        if (self.op == .IN) {
            for (self.rhs) |rhs| if (try val.equal(a, x, try rhs.get(a, item))) return true;
            return false;
        }
        const y = try self.rhs[0].get(a, item);
        if (y == .null) return false;
        switch (self.op) {
            .EQ => return val.equal(a, x, y),
            .NE => return !try val.equal(a, x, y),
            .BEGINS_WITH, .CONTAINS => return val.contains(a, x, y, self.op == .BEGINS_WITH),
            .NOT_CONTAINS => return !try val.contains(a, x, y, false),
            .ATTRIBUTE_TYPE => return eq(@tagName(try val.kind(x)), try c.str(y, "S")),
            else => {},
        }
        const cmp = try val.compare(x, y) orelse return false;
        return switch (self.op) {
            .LE => cmp != .gt,
            .GE => cmp != .lt,
            .GT => cmp == .gt,
            .LT => cmp == .lt,
            .BETWEEN => cmp != .lt and (try val.compare(x, try self.rhs[1].get(a, item)) orelse return false) != .gt,
            else => error.InvalidExpression,
        };
    }
    fn read(p: *Parser) !Check {
        const funcs = .{
            .{ "attribute_exists", Operator.NOT_NULL },     .{ "attribute_not_exists", Operator.NULL },
            .{ "contains", Operator.CONTAINS },             .{ "begins_with", Operator.BEGINS_WITH },
            .{ "attribute_type", Operator.ATTRIBUTE_TYPE },
        };
        inline for (funcs) |pair| if (p.function(pair[0])) {
            _ = p.advance();
            try p.expect("(");
            var result = Check{ .op = pair[1], .lhs = .{ .path = try p.path() } };
            if (pair[1] != .NULL and pair[1] != .NOT_NULL) {
                try p.expect(",");
                const op = try Operand.read(p);
                if (pair[1] == .ATTRIBUTE_TYPE and std.meta.stringToEnum(val.Kind, c.text(op.value, "S")) == null) return error.InvalidExpression;
                result.rhs = try p.a.dupe(Operand, &.{op});
            }
            try p.expect(")");
            return result;
        };
        const lhs = try Operand.read(p);
        const op: Operator = if (p.eat("=")) .EQ else if (p.eat("<>")) .NE else if (p.eat("<=")) .LE else if (p.eat("<")) .LT else if (p.eat(">=")) .GE else if (p.eat(">")) .GT else if (p.eat("BETWEEN")) .BETWEEN else if (p.eat("IN")) .IN else return error.InvalidExpression;
        var values: std.ArrayList(Operand) = .empty;
        if (op == .IN) try p.expect("(");
        try values.append(p.a, try Operand.read(p));
        if (op == .BETWEEN) {
            try p.expect("AND");
            try values.append(p.a, try Operand.read(p));
        } else if (op == .IN) {
            while (p.eat(",")) try values.append(p.a, try Operand.read(p));
            try p.expect(")");
        }
        try op.count(values.items.len);
        return .{ .op = op, .lhs = lhs, .rhs = values.items };
    }
    fn legacy(a: A, name: S, spec: V, key_condition: bool) !Check {
        if (spec != .object) return error.InvalidExpression;
        const lhs = Operand{ .path = try paths.root(a, name) };
        if (!key_condition and (spec.object.contains("Value") or spec.object.contains("Exists"))) {
            if (spec.object.contains("ComparisonOperator")) return error.InvalidExpression;
            const exists = spec.object.get("Exists") orelse V{ .bool = true };
            if (exists != .bool) return error.InvalidExpression;
            if (spec.object.get("Value")) |v| {
                if (!exists.bool) return error.InvalidExpression;
                try val.validate(a, v);
                return .{ .lhs = lhs, .op = .EQ, .rhs = try a.dupe(Operand, &.{.{ .value = v }}) };
            }
            return .{ .lhs = lhs, .op = if (exists.bool) .NOT_NULL else .NULL };
        }
        const comparison = c.text(spec, "ComparisonOperator");
        var upper: [32]u8 = undefined;
        const operator = if (key_condition and comparison.len <= upper.len) std.ascii.upperString(&upper, comparison) else comparison;
        const op = std.meta.stringToEnum(Operator, operator) orelse {
            if (key_condition) return error.UnsupportedKeyCondition;
            return error.InvalidExpression;
        };
        const list: []const V = if (spec.object.contains("AttributeValueList")) try c.array(spec, "AttributeValueList") else &.{};
        if (key_condition) switch (op) {
            .EQ, .LE, .LT, .GE, .GT, .BEGINS_WITH => if (list.len != 1) return error.KeyOperandCount,
            .BETWEEN => if (list.len != 2) return error.BetweenOperandCount,
            else => return error.UnsupportedKeyCondition,
        };
        try op.count(list.len);
        const rhs = try a.alloc(Operand, list.len);
        for (list, rhs) |v, *r| {
            try val.validate(a, v);
            r.* = .{ .value = v };
        }
        return .{ .lhs = lhs, .op = op, .rhs = rhs };
    }
};

const Instruction = union(enum) { check: Check, negate, both, either };
program: std.ArrayList(Instruction) = .empty,

fn unary(self: *Condition, p: *Parser, depth: usize) anyerror!void {
    if (depth > 32) return error.InvalidExpression;
    if (p.eat("NOT")) {
        try self.unary(p, depth + 1);
        try self.program.append(p.a, .negate);
    } else if (p.eat("(")) {
        try self.expression(p, depth + 1);
        try p.expect(")");
    } else try self.program.append(p.a, .{ .check = try Check.read(p) });
}
fn conjunction(self: *Condition, p: *Parser, depth: usize) !void {
    try self.unary(p, depth);
    while (p.eat("AND")) {
        try self.unary(p, depth);
        try self.program.append(p.a, .both);
    }
}
fn expression(self: *Condition, p: *Parser, depth: usize) !void {
    try self.conjunction(p, depth);
    while (p.eat("OR")) {
        try self.conjunction(p, depth);
        try self.program.append(p.a, .either);
    }
}
pub fn read(a: A, req: V, expr: S, legacy: S) !Condition {
    var result = Condition{};
    if (req != .object) return error.InvalidExpression;
    if (req.object.contains(expr)) {
        if (req.object.contains(legacy)) return error.InvalidExpression;
        var p = try Parser.init(a, req, try c.str(req, expr));
        try result.expression(&p, 0);
        try p.finish();
    } else if (req.object.get(legacy)) |v| {
        if (v != .object or v.object.count() > 256) return error.InvalidExpression;
        const op = if (eq(legacy, "KeyConditions")) "AND" else c.str(req, "ConditionalOperator") catch "AND";
        if (!eq(op, "AND") and !eq(op, "OR")) return error.InvalidExpression;
        var it = v.object.iterator();
        var first = true;
        while (it.next()) |kv| {
            try result.program.append(a, .{ .check = try Check.legacy(a, kv.key_ptr.*, kv.value_ptr.*, eq(legacy, "KeyConditions")) });
            if (!first) try result.program.append(a, if (eq(op, "AND")) .both else .either);
            first = false;
        }
    }
    return result;
}
pub fn matches(self: Condition, a: A, item: V) !bool {
    if (self.program.items.len == 0) return true;
    // At most two pending operands per nesting level, plus the current atom.
    var stack: [70]bool = undefined;
    var len: usize = 0;
    for (self.program.items) |inst| switch (inst) {
        .check => |check| {
            if (len == stack.len) return error.InvalidExpression;
            stack[len] = try check.eval(a, item);
            len += 1;
        },
        .negate => stack[len - 1] = !stack[len - 1],
        .both, .either => {
            len -= 1;
            stack[len - 1] = if (inst == .both) stack[len - 1] and stack[len] else stack[len - 1] or stack[len];
        },
    };
    return stack[0];
}

pub fn filterKey(self: Condition, names: [2]S) ?S {
    for (self.program.items) |inst| if (inst == .check) {
        if (inst.check.lhs.isKey(names)) return inst.check.lhs.path[0].name;
        for (inst.check.rhs) |op| if (op.isKey(names)) return op.path[0].name;
    };
    return null;
}
pub fn validateKeys(self: Condition, a: A, names: [2]S, types: [2]?val.Kind) !void {
    // Resolve the primary and sort predicates before checking values.
    // A missing partition key takes precedence over a malformed sort key.
    var parts = [_]?Check{ null, null };
    var unsupported = false;
    for (self.program.items) |inst| switch (inst) {
        .both => {},
        .check => |check| {
            if (check.lhs.size or check.lhs.path.len != 1 or !check.lhs.isKey(names)) {
                unsupported = true;
                continue;
            }
            const idx: usize = if (eq(check.lhs.path[0].name, names[0])) 0 else 1;
            if (parts[idx] != null) return error.UnsupportedKeyCondition;
            parts[idx] = check;
        },
        else => return error.UnsupportedKeyCondition,
    };
    if (parts[0] == null) return error.InvalidKey;
    if (unsupported or parts[0].?.op != .EQ) return error.UnsupportedKeyCondition;
    for (parts, 0..) |part, idx| {
        const check = part orelse continue;
        switch (check.op) {
            .EQ, .LT, .LE, .GT, .GE, .BETWEEN, .BEGINS_WITH => {},
            else => return error.UnsupportedKeyCondition,
        }
        for (check.rhs) |value| {
            const actual = try val.kind(value.value);
            if ((types[idx] != null and types[idx].? != actual) or (check.op == .BEGINS_WITH and actual == .N))
                return error.ConditionTypeMismatch;
            _ = try val.key(a, value.value, types[idx], if (idx == 0) 2048 else 1024);
        }
    }
}

test "precedence, range checks and nested condition functions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const item = try c.parse(a,
        \\{"count":{"N":"2"},"words":{"L":[{"S":"red"},{"S":"blue"}]},"null":{"NULL":true}}
    );
    var req = try c.parse(a,
        \\{"ExpressionAttributeValues":{":n":{"N":"1"},":k":{"N":"2"},":red":{"S":"red"},":type":{"S":"NULL"}}}
    );
    for ([_]S{
        "count = :k OR count = :n AND attribute_not_exists(count)",
        "(count BETWEEN :n AND :k) AND NOT (count <= :n OR attribute_exists(missing))",
        "contains(words,:red) AND size(words)=:k AND words[0] IN (:red,:k)",
        "attribute_type(null,:type) AND attribute_not_exists(words[2])",
    }) |expr| {
        try req.object.put(a, "ConditionExpression", c.string(expr));
        const condition = try read(a, req, "ConditionExpression", "Expected");
        try std.testing.expect(try condition.matches(a, item));
    }
    try req.object.put(a, "ConditionExpression", c.string("NOT " ** 33 ++ "count=:k"));
    try std.testing.expectError(error.InvalidExpression, read(a, req, "ConditionExpression", "Expected"));
}

/// A PartiQL mutation must prove that a single primary key is addressed.
/// Only conjunctive equality checks can supply a key. Other predicates
/// still run as a condition on the item before changing it.
pub fn exactKey(self: Condition, a: A, names: [2]S) !V {
    var key = c.object();
    for (self.program.items) |inst| switch (inst) {
        .both => {},
        .check => |check| {
            if (!check.lhs.isKey(names)) continue;
            if (check.lhs.size or check.lhs.path.len != 1 or check.op != .EQ or check.rhs[0].value == .null) return error.InvalidKey;
            const name = check.lhs.path[0].name;
            if (key.object.contains(name)) return error.InvalidKey;
            try key.object.put(a, name, check.rhs[0].value);
        },
        else => return error.InvalidKey,
    };
    for (names) |name| if (name.len > 0 and !key.object.contains(name)) return error.InvalidKey;
    return key;
}
