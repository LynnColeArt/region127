const std = @import("std");
const c = @import("core.zig");
const paths = @import("ddb_path.zig");
const val = @import("ddb_value.zig");
const A = c.A;
const V = c.V;
const S = c.S;
const Parser = paths.Parser;

const Action = enum { SET, REMOVE, ADD, DELETE };
const Edit = struct { path: paths.Path, value: V };
const Plan = struct {
    a: A,
    item: V,
    keys: [2]S,
    changed: paths.Projection = .{},
    edits: std.ArrayList(Edit) = .empty,
    list_budget: usize = val.max_item,

    fn atom(self: *Plan, p: *Parser, depth: usize) anyerror!V {
        if (depth > 32) return error.InvalidExpression;
        if (c.starts(p.token, ":")) return p.value();
        if (p.function("if_not_exists")) {
            _ = p.advance();
            try p.expect("(");
            const old = paths.lookup(self.item, try p.path());
            try p.expect(",");
            const next = try self.atom(p, depth + 1);
            try p.expect(")");
            return if (old != .null) old else next;
        }
        if (p.function("list_append")) {
            _ = p.advance();
            try p.expect("(");
            const left = try c.array(try self.atom(p, depth + 1), "L");
            try p.expect(",");
            const right = try c.array(try self.atom(p, depth + 1), "L");
            try p.expect(")");
            if (left.len + right.len > self.list_budget) return error.ItemTooLarge;
            self.list_budget -= left.len + right.len;
            var result = val.list(self.a);
            try result.array.appendSlice(left);
            try result.array.appendSlice(right);
            return val.wrap(self.a, .L, result);
        }
        const value = paths.lookup(self.item, try p.path());
        if (value == .null) return error.InvalidExpression;
        return value;
    }
    fn rhs(self: *Plan, p: *Parser) !V {
        const lhs = try self.atom(p, 0);
        const subtract = p.eat("-");
        if (!subtract and !p.eat("+")) return lhs;
        return val.arithmetic(self.a, lhs, try self.atom(p, 0), subtract);
    }
    fn add(self: *Plan, action: Action, path: paths.Path, input: V) !void {
        for (self.keys) |key| if (c.eq(key, path[0].name)) return error.UpdateKey;
        try self.changed.add(self.a, path);
        const value = switch (action) {
            .SET => input,
            .REMOVE => V.null,
            .ADD, .DELETE => blk: {
                if (path.len != 1) return error.InvalidExpression;
                break :blk try val.modify(self.a, paths.lookup(self.item, path), input, action == .DELETE);
            },
        };
        try self.edits.append(self.a, .{ .path = path, .value = value });
    }
    fn expression(self: *Plan, req: V) !void {
        if (req.object.contains("AttributeUpdates")) return error.InvalidExpression;
        var p = try Parser.init(self.a, req, try c.str(req, "UpdateExpression"));
        var seen = std.EnumSet(Action).initEmpty();
        while (p.token.len != 0) {
            const action: Action = if (p.eat("SET")) .SET else if (p.eat("REMOVE")) .REMOVE else if (p.eat("ADD")) .ADD else if (p.eat("DELETE")) .DELETE else return error.InvalidExpression;
            if (seen.contains(action)) return error.InvalidExpression;
            seen.insert(action);
            while (true) {
                const path = try p.path();
                const value = switch (action) {
                    .SET => blk: {
                        try p.expect("=");
                        break :blk try self.rhs(&p);
                    },
                    .REMOVE => V.null,
                    .ADD, .DELETE => try p.value(),
                };
                try self.add(action, path, value);
                if (!p.eat(",")) break;
            }
        }
    }
    fn legacy(self: *Plan, v: V) !void {
        if (v != .object or v.object.count() > 256) return error.InvalidExpression;
        var it = v.object.iterator();
        while (it.next()) |entry| {
            const spec = entry.value_ptr.*;
            const field = try paths.root(self.a, entry.key_ptr.*);
            const value = c.get(spec, "Value");
            const op = c.str(spec, "Action") catch "PUT";
            const action: Action = if (c.eq(op, "ADD")) .ADD else if (c.eq(op, "DELETE")) (if (value == .null) .REMOVE else .DELETE) else if (c.eq(op, "PUT")) .SET else return error.InvalidExpression;
            if (action != .REMOVE) try val.validate(self.a, value);
            try self.add(action, field, value);
        }
    }
};

pub const Result = struct { item: V, changed: paths.Projection };

/// Resolve every operand against the original document. Apply to a separate
/// copy, avoiding pointers into lists and maps as they grow or shrink.
pub fn apply(a: A, req: V, keys: [2]S, item: V) !Result {
    if (req != .object or item != .object) return error.InvalidExpression;
    var plan = Plan{ .a = a, .item = item, .keys = keys };
    if (req.object.contains("UpdateExpression")) try plan.expression(req) else if (req.object.get("AttributeUpdates")) |legacy| try plan.legacy(legacy);
    var updated = try c.from(a, item);
    for (plan.edits.items) |edit| try paths.assign(a, &updated, edit.path, edit.value);
    try val.validateItem(a, updated);
    return .{ .item = updated, .changed = plan.changed };
}

test "updates use pre-update values and reject intersecting paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const item = try c.parse(a,
        \\{"id":{"S":"key"},"n":{"N":"0.2"},"tags":{"SS":["red","blue"]},"map":{"M":{"x":{"S":"old"}}}}
    );
    var req = try c.parse(a,
        \\{"ExpressionAttributeValues":{":x":{"S":"new"},":n":{"N":"0.1"},":red":{"SS":["red"]},":list":{"L":[{"N":"1"}]},":empty":{"L":[]}}}
    );
    try req.object.put(a, "UpdateExpression", c.string("SET map.x=:x, old=map.x, names=list_append(if_not_exists(names,:empty),:list) ADD n :n DELETE tags :red"));
    const keys = [2]S{ "id", "" };
    const result = try apply(a, req, keys, item);
    try std.testing.expectEqualStrings("old", c.text(c.get(result.item, "old"), "S"));
    try std.testing.expectEqualStrings("0.3", c.text(c.get(result.item, "n"), "N"));
    try std.testing.expectEqualStrings("blue", (try c.array(c.get(result.item, "tags"), "SS"))[0].string);
    try std.testing.expectEqual(1, (try c.array(c.get(result.item, "names"), "L")).len);
    try req.object.put(a, "UpdateExpression", c.string("SET map.x=:x REMOVE map"));
    try std.testing.expectError(error.OverlappingPaths, apply(a, req, keys, item));
    try req.object.put(a, "UpdateExpression", c.string("REMOVE id"));
    try std.testing.expectError(error.UpdateKey, apply(a, req, keys, item));
}
