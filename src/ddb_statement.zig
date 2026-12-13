// A single-statement PartiQL subset. Compile to the same checked condition,
// update, projection and scan operations as the JSON APIs. Every parameter
// remains an AttributeValue, including strings that look like SQL syntax.
const std = @import("std");
const c = @import("core.zig");
const val = @import("ddb_value.zig");
const Table = @import("ddb_table.zig");
const Condition = @import("ddb_condition.zig");
const A = c.A;
const V = c.V;
const S = c.S;
const eq = c.eq;
const insensitive = std.ascii.eqlIgnoreCase;

const reserved = @embedFile("ddb_reserved.txt"); // Flocigo internal/partiql/reserved.go
pub fn isReserved(name: S) bool {
    var it = std.mem.tokenizeScalar(u8, reserved, '\n');
    while (it.next()) |word| {
        if (insensitive(name, word)) return true;
    }
    return false;
}

const Token = struct {
    kind: enum { word, identifier, string, number, symbol },
    text: S,

    fn is(self: Token, keyword: S) bool {
        return (self.kind == .word or self.kind == .symbol) and insensitive(self.text, keyword);
    }
    fn identifier(self: Token) !S {
        if (self.text.len == 0) return error.InvalidStatement;
        if (self.kind == .identifier) return self.text;
        if (self.kind != .word or isReserved(self.text)) return error.InvalidIdentifier;
        return self.text;
    }
};

fn tokenize(a: A, statement: S) ![]const Token {
    if (statement.len > 8192) return error.InvalidStatement;
    var tokens: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < statement.len) {
        if (tokens.items.len >= 1024) return error.InvalidStatement;
        const start = i;
        const b = statement[i];
        i += 1;
        var token = Token{ .kind = .symbol, .text = statement[start..i] };
        switch (b) {
            ' ', '\r', '\n', '\t' => continue,
            '"', '\'' => {
                var value: std.ArrayList(u8) = .empty;
                while (i < statement.len) {
                    const ch = statement[i];
                    i += 1;
                    if (ch == b) {
                        if (i == statement.len or statement[i] != b) break;
                        i += 1;
                    }
                    try value.append(a, ch);
                } else return error.InvalidStatement;
                token = .{ .kind = if (b == '\'') .string else .identifier, .text = value.items };
            },
            'a'...'z', 'A'...'Z', '_' => {
                while (i < statement.len and (std.ascii.isAlphanumeric(statement[i]) or statement[i] == '_')) i += 1;
                token = .{ .kind = .word, .text = statement[start..i] };
            },
            '0'...'9' => {
                while (i < statement.len and std.ascii.isDigit(statement[i])) i += 1;
                if (i < statement.len and statement[i] == '.') {
                    i += 1;
                    while (i < statement.len and std.ascii.isDigit(statement[i])) i += 1;
                }
                if (i < statement.len and (statement[i] == 'e' or statement[i] == 'E')) {
                    i += 1;
                    if (i < statement.len and (statement[i] == '-' or statement[i] == '+')) i += 1;
                    while (i < statement.len and std.ascii.isDigit(statement[i])) i += 1;
                }
                token = .{ .kind = .number, .text = statement[start..i] };
            },
            '<', '>' => if (i < statement.len and (statement[i] == '=' or (b == '<' and statement[i] == '>'))) {
                i += 1;
                token.text = statement[start..i];
            },
            '?', '=', '.', '*', ',', ':', '[', ']', '(', ')', '{', '}', '+', '-' => {},
            ';' => if (std.mem.trim(u8, statement[i..], " \r\n\t").len == 0) break else return error.InvalidStatement,
            else => return error.InvalidStatement,
        }
        try tokens.append(a, token);
    }
    return tokens.items;
}

pub const Plan = struct {
    op: enum { select, insert, update, delete },
    table: Table,
    request: V,
    order: ?S = null,
    returning: S = "NONE",
    fingerprint: S = "",
};

const Parser = struct {
    a: A,
    tokens: []const Token,
    params: []const V,
    attrs: V = c.object(),
    values: V = c.object(),

    fn peek(self: Parser, s: S) bool {
        return self.tokens.len > 0 and self.tokens[0].is(s);
    }
    fn next(self: *Parser) !Token {
        if (self.tokens.len == 0) return error.InvalidStatement;
        const t = self.tokens[0];
        self.tokens = self.tokens[1..];
        return t;
    }
    fn eat(self: *Parser, s: S) bool {
        if (!self.peek(s)) return false;
        self.tokens = self.tokens[1..];
        return true;
    }
    fn expect(self: *Parser, s: S) !void {
        if (!self.eat(s)) return error.InvalidStatement;
    }
    fn literal(self: *Parser, depth: usize) anyerror!V {
        if (depth > 28) return error.InvalidStatement;
        const t = try self.next();
        if (t.is("?")) {
            if (self.params.len == 0) return error.MissingParameter;
            const value = self.params[0];
            self.params = self.params[1..];
            try val.validate(self.a, value);
            return value;
        }
        if (t.is("{")) {
            var result = c.object();
            if (!self.eat("}")) {
                while (true) {
                    const key = try self.next();
                    if (key.kind != .string or key.text.len == 0 or result.object.contains(key.text)) return error.InvalidStatement;
                    try self.expect(":");
                    const v = try self.literal(depth + 1);
                    try result.object.put(self.a, key.text, v);
                    if (!self.eat(",")) break;
                }
                try self.expect("}");
            }
            return val.wrap(self.a, .M, result);
        }
        if (t.is("[")) {
            var list = val.list(self.a);
            if (!self.eat("]")) {
                while (true) {
                    try list.array.append(try self.literal(depth + 1));
                    if (!self.eat(",")) break;
                }
                try self.expect("]");
            }
            return val.wrap(self.a, .L, list);
        }
        if (t.kind == .string) return val.wrap(self.a, .S, c.string(t.text));
        if (t.kind == .number) return val.wrap(self.a, .N, c.string(t.text));
        if (t.is("-")) {
            const n = try self.next();
            if (n.kind != .number) return error.InvalidStatement;
            return val.wrap(self.a, .N, c.string(try c.fmt(self.a, "-{s}", .{n.text})));
        }
        if (t.is("NULL")) return val.wrap(self.a, .NULL, .{ .bool = true });
        if (t.is("TRUE") or t.is("FALSE")) return val.wrap(self.a, .BOOL, .{ .bool = t.is("TRUE") });
        return error.InvalidStatement;
    }
    fn alias(self: *Parser, name: S) !S {
        const alias_name = try c.fmt(self.a, "#a{d}", .{self.attrs.object.count()});
        try self.attrs.object.put(self.a, alias_name, c.string(name));
        return alias_name;
    }
    fn expr(self: *Parser, stop: S) !S {
        var out: std.Io.Writer.Allocating = .init(self.a);
        var prev: ?Token = null;
        while (self.tokens.len != 0 and !self.peek(stop)) {
            const tok = self.tokens[0];
            const after_operand = if (prev) |last| (last.kind == .word or last.kind == .identifier or last.kind == .number or last.is(")") or last.is("]") or last.is("?")) else false;
            const part: S = blk: {
                if (tok.is("[") and after_operand) {
                    try self.expect("[");
                    const index = try self.next();
                    if (index.kind != .number) return error.InvalidStatement;
                    try self.expect("]");
                    prev = .{ .kind = .symbol, .text = "]" };
                    try out.writer.print("[{s}] ", .{index.text});
                    continue;
                }
                if (tok.kind == .string or tok.kind == .number or tok.is("?") or tok.is("TRUE") or tok.is("FALSE") or tok.is("NULL") or tok.is("{") or tok.is("[") or (tok.is("-") and !after_operand)) {
                    const v = try self.literal(0);
                    const key = try c.fmt(self.a, ":v{d}", .{self.values.object.count()});
                    try self.values.object.put(self.a, key, v);
                    break :blk key;
                }
                _ = try self.next();
                if (tok.kind == .symbol) {
                    if (tok.is(":") or tok.is("}")) return error.InvalidStatement;
                    break :blk tok.text;
                }
                for ([_]S{ "AND", "NOT", "OR", "IN", "BETWEEN", "SET", "REMOVE", "ADD", "DELETE" }) |kw| {
                    if (tok.is(kw)) break :blk tok.text;
                }
                if (self.peek("(")) {
                    for ([_]S{ "attribute_exists", "attribute_not_exists", "attribute_type", "contains", "begins_with", "size", "list_append", "if_not_exists" }) |f| {
                        if (tok.is(f)) break :blk tok.text;
                    }
                }
                break :blk try self.alias(try tok.identifier());
            };
            try out.writer.print("{s} ", .{part});
            prev = tok;
        }
        if (out.written().len == 0) return error.InvalidStatement;
        return out.written();
    }
};

pub fn compile(db: *c.Store, a: A, payload: V) !Plan {
    const statement = try c.str(payload, "Statement");
    const parameters = if (payload.object.contains("Parameters")) try c.array(payload, "Parameters") else &.{};
    if (parameters.len > 100) return error.InvalidStatement;
    var p = Parser{ .a = a, .tokens = try tokenize(a, statement), .params = parameters };
    var req = c.object();
    const op: @FieldType(Plan, "op") = if (p.eat("SELECT")) .select else if (p.eat("INSERT")) .insert else if (p.eat("UPDATE")) .update else if (p.eat("DELETE")) .delete else return error.InvalidStatement;
    switch (op) {
        .select => {
            if (!p.eat("*")) try req.object.put(a, "ProjectionExpression", c.string(try p.expr("FROM")));
            try p.expect("FROM");
        },
        .delete => try p.expect("FROM"),
        .insert => try p.expect("INTO"),
        .update => {},
    }
    const name = try (try p.next()).identifier();
    try req.object.put(a, "TableName", c.string(name));
    const table = try Table.load(db, a, try Table.tableName(req));
    var plan = Plan{ .op = op, .table = table, .request = .null };
    switch (op) {
        .select => {
            if (p.eat(".")) try req.object.put(a, "IndexName", c.string(try (try p.next()).identifier()));
            if (p.eat("WHERE")) try req.object.put(a, "FilterExpression", c.string(try p.expr("ORDER")));
            if (p.eat("ORDER")) {
                try p.expect("BY");
                plan.order = try (try p.next()).identifier();
                const desc = p.eat("DESC");
                if (!desc) _ = p.eat("ASC");
                try req.object.put(a, "ScanIndexForward", .{ .bool = !desc });
            }
            for ([_]S{ "Limit", "ConsistentRead" }) |k| if (payload.object.get(k)) |v| try req.object.put(a, k, v);
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(try c.encode(a, .{ statement, parameters }), &hash, .{});
            plan.fingerprint = try c.base64(a, &hash);
            if (payload.object.contains("NextToken")) {
                const token = try c.str(payload, "NextToken");
                if (token.len > 128 * 1024) return error.InvalidToken;
                const cursor = try c.parse(a, try c.unbase64(a, token));
                if (!eq(c.text(cursor, "statement"), plan.fingerprint)) return error.InvalidToken;
                try req.object.put(a, "ExclusiveStartKey", try c.field(cursor, "key"));
            }
        },
        .insert => {
            try p.expect("VALUE");
            const item = try c.field(try p.literal(0), "M");
            try req.object.put(a, "Item", item);
            try req.object.put(a, "ConditionExpression", c.string(try c.fmt(a, "attribute_not_exists({s})", .{try p.alias(table.primary.names[0])})));
        },
        .update, .delete => {
            if (op == .update) try req.object.put(a, "UpdateExpression", c.string(try p.expr("WHERE")));
            try p.expect("WHERE");
            try req.object.put(a, "ConditionExpression", c.string(try p.expr("RETURNING")));
        },
    }
    if (op != .select) {
        if (payload.object.contains("NextToken") or payload.object.contains("Limit")) return error.InvalidStatement;
        if (payload.object.get("ReturnValuesOnConditionCheckFailure")) |failure| try req.object.put(a, "ReturnValuesOnConditionCheckFailure", failure);
        if (p.eat("RETURNING")) {
            const all = p.eat("ALL");
            if (!all) try p.expect("MODIFIED");
            const old = p.eat("OLD");
            if (!old) try p.expect("NEW");
            try p.expect("*");
            if (op == .insert or (op == .delete and (!all or !old))) return error.InvalidStatement;
            plan.returning = if (all) (if (old) "ALL_OLD" else "ALL_NEW") else if (old) "UPDATED_OLD" else "UPDATED_NEW";
            try req.object.put(a, "ReturnValues", c.string(plan.returning));
        }
    }
    if (p.tokens.len != 0 or p.params.len != 0) return error.InvalidStatement;
    try req.object.put(a, "ExpressionAttributeNames", p.attrs);
    try req.object.put(a, "ExpressionAttributeValues", p.values);
    if (op == .update or op == .delete) {
        const condition = try Condition.read(a, req, "ConditionExpression", "Expected");
        try req.object.put(a, "Key", try condition.exactKey(a, table.primary.names));
    }
    plan.request = req;
    return plan;
}
