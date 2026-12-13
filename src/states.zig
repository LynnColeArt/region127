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
const next = c.next;
const list = c.list;

pub fn handle(db: *Store, a: A, op: S, v: V, now: i64) !Response {
    if (eq(op, "ListStateMachines")) return json(a, .{ .stateMachines = try list(db, a, "machine/") });
    if (eq(op, "DescribeExecution") or eq(op, "StopExecution")) {
        const key = try join(a, &.{ "exec", try nameOf(v, "executionArn") });
        const ex = try parse(a, db.get(key) orelse return missing(a));
        if (eq(op, "StopExecution")) return jerr(a, "ExecutionNotRunning");
        return json(a, ex);
    }
    if (eq(op, "CreateStateMachine")) {
        const n = try nameOf(v, "name");
        const arn = try fmt(a, "arn:aws:states:us-east-1:123456789012:stateMachine:{s}", .{n});
        const key = try join(a, &.{ "machine", arn });
        if (db.get(key) != null) return jerr(a, "StateMachineAlreadyExists");
        const def = try str(v, "definition");
        const doc = try parse(a, def);
        _ = try field(try field(doc, "States"), try str(doc, "StartAt"));
        try db.save(key, try encode(a, .{ .stateMachineArn = arn, .name = n, .definition = def, .status = "ACTIVE", .creationDate = now }));
        return json(a, .{ .stateMachineArn = arn, .creationDate = now });
    }
    const arn = try nameOf(v, "stateMachineArn");
    const key = try join(a, &.{ "machine", arn });
    const machine = try parse(a, db.get(key) orelse return missing(a));
    if (eq(op, "DescribeStateMachine")) return json(a, machine);
    if (eq(op, "DeleteStateMachine")) {
        try db.remove(key);
        return empty();
    }
    if (eq(op, "ListExecutions")) {
        var result: std.ArrayList(V) = .empty;
        for (try list(db, a, "exec/")) |ex| if (eq(try str(ex, "stateMachineArn"), arn)) {
            try result.append(a, ex);
        };
        return json(a, .{ .executions = result.items });
    }
    if (!eq(op, "StartExecution")) return unknown(a);
    const n = if (v.object.contains("name")) try nameOf(v, "name") else try next(db, a);
    const id = try fmt(a, "arn:aws:states:us-east-1:123456789012:execution:{s}:{s}", .{ try str(machine, "name"), n });
    const k = try join(a, &.{ "exec", id });
    if (db.get(k) != null) return jerr(a, "ExecutionAlreadyExists");
    const doc = try parse(a, try str(machine, "definition"));
    var current = try str(doc, "StartAt");
    const input = str(v, "input") catch "{}";
    _ = try parse(a, input);
    var output: S = input;
    var status: S = "SUCCEEDED";
    for (0..1024) |_| {
        const state = try field(try field(doc, "States"), current);
        const kind = try str(state, "Type");
        if (eq(kind, "Succeed")) break;
        if (eq(kind, "Fail")) {
            status = "FAILED";
            break;
        }
        if (eq(kind, "Choice")) {
            const obj = try parse(a, output);
            const choices = try array(state, "Choices");
            for (choices) |choice| {
                const variable = try str(choice, "Variable");
                if (!starts(variable, "$.")) return error.Invalid;
                const val = field(obj, variable[2..]) catch continue;
                var matched = false;
                inline for (.{ "Equals", "StringEquals", "NumericEquals", "BooleanEquals" }) |label| {
                    if (choice.object.get(label)) |expected| matched = eq(try encode(a, val), try encode(a, expected));
                }
                if (matched) {
                    current = try str(choice, "Next");
                    break;
                }
            } else current = try str(state, "Default");
            continue;
        }
        if (!eq(kind, "Pass") and !eq(kind, "Task") and !eq(kind, "Map") and !eq(kind, "Parallel")) return jerr(a, "UnsupportedState");
        if (state.object.get("Result")) |result| output = try encode(a, result);
        if (state.object.get("End")) |end| if (end == .bool and end.bool) break;
        current = try str(state, "Next");
    } else return jerr(a, "ExecutionLimitExceeded");
    try db.save(k, try encode(a, .{ .executionArn = id, .stateMachineArn = arn, .name = n, .status = status, .input = input, .output = output, .startDate = now, .endDate = now }));
    return json(a, .{ .executionArn = id, .startDate = now });
}
