const std = @import("std");
const c = @import("core.zig");
const val = @import("ddb_value.zig");
const S = c.S;
const A = c.A;
const V = c.V;
const eq = c.eq;

const Part = struct { name: S = "", index: ?usize = null };
pub const Path = []const Part;
pub fn root(a: A, name: S) !Path {
    if (name.len == 0) return error.InvalidPath;
    return a.dupe(Part, &.{.{ .name = name }});
}

pub const Parser = struct {
    a: A,
    req: V,
    rest: S,
    token: S = "",

    pub fn init(a: A, req: V, expr: S) !Parser {
        if (expr.len == 0 or expr.len > 4096) return error.InvalidExpression;
        var p = Parser{ .a = a, .req = req, .rest = expr };
        _ = p.advance();
        if (p.token.len == 0) return error.InvalidExpression;
        return p;
    }
    fn word(b: u8) bool {
        return std.ascii.isAlphanumeric(b) or b == '_';
    }
    pub fn advance(self: *Parser) S {
        const prev = self.token;
        const s = std.mem.trimStart(u8, self.rest, " \t\r\n");
        if (s.len == 0) {
            self.token = "";
            return prev;
        }
        var n: usize = 1;
        if (word(s[0]) or s[0] == '#' or s[0] == ':') {
            while (n < s.len and word(s[n])) : (n += 1) {}
        } else if (s.len > 1 and ((s[0] == '<' and (s[1] == '>' or s[1] == '=')) or (s[0] == '>' and s[1] == '='))) n = 2;
        self.token = s[0..n];
        self.rest = s[n..];
        return prev;
    }
    pub fn eat(self: *Parser, s: S) bool {
        if (!std.ascii.eqlIgnoreCase(self.token, s)) return false;
        _ = self.advance();
        return true;
    }
    pub fn expect(self: *Parser, s: S) !void {
        if (!self.eat(s)) return error.InvalidExpression;
    }
    pub fn function(self: Parser, s: S) bool {
        return std.ascii.eqlIgnoreCase(self.token, s) and c.starts(std.mem.trimStart(u8, self.rest, " \r\n\t"), "(");
    }
    pub fn finish(self: Parser) !void {
        if (self.token.len != 0) return error.InvalidExpression;
    }
    fn name(self: *Parser) !S {
        const tok = self.advance();
        if (tok.len != 0 and std.ascii.isAlphabetic(tok[0])) return tok;
        if (tok.len < 2 or tok[0] != '#') return error.InvalidExpression;
        const names = try c.field(self.req, "ExpressionAttributeNames");
        return c.str(names, tok) catch c.str(names, tok[1..]);
    }
    pub fn value(self: *Parser) !V {
        const tok = self.advance();
        if (tok.len < 2 or tok[0] != ':') return error.InvalidExpression;
        const values = try c.field(self.req, "ExpressionAttributeValues");
        // Accept both the SDK spelling and Flocigo's unprefixed map key.
        const v = c.field(values, tok) catch try c.field(values, tok[1..]);
        try val.validate(self.a, v);
        return v;
    }
    pub fn path(self: *Parser) !Path {
        var parts: std.ArrayList(Part) = .empty;
        try parts.append(self.a, .{ .name = try self.name() });
        while (true) {
            if (self.eat(".")) {
                try parts.append(self.a, .{ .name = try self.name() });
            } else if (self.eat("[")) {
                const digits = self.advance();
                for (digits) |b| if (!std.ascii.isDigit(b)) return error.InvalidPath;
                const i = try std.fmt.parseInt(usize, digits, 10);
                try self.expect("]");
                try parts.append(self.a, .{ .index = i });
            } else break;
            if (parts.items.len > 32) return error.InvalidPath;
        }
        return parts.items;
    }
};

pub fn lookup(item: V, path: Path) V {
    var v = item;
    for (path, 0..) |part, i| {
        if (part.index) |index| {
            const items = c.array(v, "L") catch return .null;
            if (index >= items.len) return .null;
            v = items[index];
        } else v = c.get(if (i == 0) v else c.get(v, "M"), part.name);
    }
    return v;
}

fn child(parent: *V, tag: S) !*V {
    if (parent.* != .object) return error.InvalidPath;
    return parent.object.getPtr(tag) orelse return error.InvalidPath;
}
/// A direct pointer never outlives a change of its parent container.
pub fn assign(a: A, item: *V, path: Path, value: V) !void {
    var v = item;
    for (path, 0..) |part, i| {
        const last = i + 1 == path.len;
        if (part.index) |index| {
            const list = try child(v, "L");
            if (list.* != .array) return error.InvalidPath;
            const values = list.array.items;
            if (index >= values.len) {
                if (!last) return error.InvalidPath;
                if (value != .null) try list.array.append(value);
                return;
            }
            if (last) {
                if (value == .null) _ = list.array.orderedRemove(index) else values[index] = value;
                return;
            }
            v = &values[index];
        } else {
            const map = if (i == 0) v else try child(v, "M");
            if (map.* != .object) return error.InvalidPath;
            if (last) {
                if (value == .null) _ = map.object.swapRemove(part.name) else try map.object.put(a, part.name, value);
                return;
            }
            v = try child(map, part.name);
        }
    }
}

/// Shared document path prefixes form a tree. Project list indices in source
/// order without allocating space up to a client-supplied index.
pub const Projection = struct {
    whole: bool = false,
    keys: std.StringArrayHashMapUnmanaged(*Projection) = .empty,
    indices: std.AutoArrayHashMapUnmanaged(usize, *Projection) = .empty,

    pub fn read(a: A, req: V) !Projection {
        var result = Projection{};
        if (req != .object) return error.InvalidExpression;
        if (req.object.contains("ProjectionExpression")) {
            if (req.object.contains("AttributesToGet")) return error.InvalidExpression;
            var p = try Parser.init(a, req, try c.str(req, "ProjectionExpression"));
            while (true) {
                try result.add(a, try p.path());
                if (!p.eat(",")) break;
            }
            try p.finish();
        } else if (req.object.contains("AttributesToGet")) {
            const fields = try c.array(req, "AttributesToGet");
            if (fields.len == 0) return error.InvalidExpression;
            for (fields) |name| {
                if (name != .string) return error.InvalidExpression;
                try result.add(a, try root(a, name.string));
            }
        }
        return result;
    }
    pub fn empty(self: Projection) bool {
        return self.keys.count() == 0 and self.indices.count() == 0;
    }
    pub fn add(self: *Projection, a: A, path: Path) !void {
        var tree = self;
        for (path) |part| {
            if (tree.whole) return error.OverlappingPaths;
            const slot = if (part.index) |i| blk: {
                const loc = try tree.indices.getOrPut(a, i);
                if (!loc.found_existing) loc.value_ptr.* = try create(a);
                break :blk loc.value_ptr.*;
            } else blk: {
                const loc = try tree.keys.getOrPut(a, part.name);
                if (!loc.found_existing) loc.value_ptr.* = try create(a);
                break :blk loc.value_ptr.*;
            };
            tree = slot;
        }
        if (tree.whole or !tree.empty()) return error.OverlappingPaths;
        tree.whole = true;
    }
    fn create(a: A) !*Projection {
        const n = try a.create(Projection);
        n.* = .{};
        return n;
    }
    pub fn project(self: Projection, a: A, item: V) anyerror!V {
        if (self.empty()) return item;
        var result = c.object();
        var it = self.keys.iterator();
        while (it.next()) |kv| {
            const name = kv.key_ptr.*;
            const projected = try kv.value_ptr.*.attribute(a, c.get(item, name));
            if (projected != .null) try result.object.put(a, name, projected);
        }
        return result;
    }
    fn attribute(self: Projection, a: A, attr: V) anyerror!V {
        if (attr == .null or self.whole) return attr;
        if (c.get(attr, "M") == .object) {
            const map = try self.project(a, c.get(attr, "M"));
            if (map.object.count() > 0) return val.wrap(a, .M, map);
        } else if (c.get(attr, "L") == .array) {
            var result = val.list(a);
            for (try c.array(attr, "L"), 0..) |element, i| if (self.indices.get(i)) |tree| {
                const v = try tree.attribute(a, element);
                if (v != .null) try result.array.append(v);
            };
            if (result.array.items.len > 0) return val.wrap(a, .L, result);
        }
        return .null;
    }
};

test "projection merges list paths without filling sparse indices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = try c.parse(a,
        \\{"ProjectionExpression":"#n.q[2], #n.q[1], #n.q[999999999], #n.z","ExpressionAttributeNames":{"#n":"a.b"}}
    );
    const item = try c.parse(a,
        \\{"a.b":{"M":{"q":{"L":[{"N":"0"},{"N":"1"},{"N":"2"}]},"z":{"S":"abc"}}}}
    );
    const tree = try Projection.read(a, req);
    const got = try tree.project(a, item);
    try std.testing.expectEqualStrings(
        \\{"a.b":{"M":{"q":{"L":[{"N":"1"},{"N":"2"}]},"z":{"S":"abc"}}}}
    , try c.encode(a, got));
    try std.testing.expectError(error.OverlappingPaths, Projection.read(a, try c.from(a, .{ .ProjectionExpression = "foo.a, foo" })));
}
