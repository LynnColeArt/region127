//! The Go executable runs ASL synchronously. Task, Map and Parallel nodes
//! advance through the graph without calling external services.
const std = @import("std");
const c = @import("core.zig");
const Io = c.Io;
const A = c.A;
const S = c.S;
const V = c.V;
const Store = c.Store;
const Response = c.Response;
const fmt = c.fmt;
const json = c.json;
const eq = c.eq;
const text = c.text;

const Operation = enum {
    CreateStateMachine,
    DescribeStateMachine,
    DeleteStateMachine,
    ListStateMachines,
    StartExecution,
    DescribeExecution,
    ListExecutions,
    StopExecution,
};
const arnPrefix = "arn:aws:states:us-east-1:000000000000:";
const errorPrefix = "com.amazonaws.swf.service.v2.model#";
fn now(io: Io) i64 {
    return Io.Timestamp.now(io, .real).toSeconds();
}
pub fn invalid(a: A, reason: S) !Response {
    return c.fault(a, errorPrefix ++ "InvalidDefinition", reason);
}
fn missing(a: A, kind: S, arn: S) !Response {
    return c.fault(a, errorPrefix ++ "ExecutionDoesNotExist", try fmt(a, "{s} Does Not Exist: {s}", .{ kind, arn }));
}
fn create(db: *Store, a: A, v: V, io: Io) !Response {
    const n = text(v, "name");
    if (n.len == 0) return invalid(a, "name must not be empty.");
    const def = text(v, "definition");
    if (def.len == 0) return invalid(a, "definition must not be empty.");
    const doc = c.parse(a, def) catch return invalid(a, "definition must be a valid ASL JSON document.");
    if (doc != .object) return invalid(a, "definition must be a valid ASL JSON document.");
    const key = try c.join(a, &.{ "machine", n });
    if (db.get(key) != null) return c.fault(a, errorPrefix ++ "ConflictException", try fmt(a, "State Machine {s} already exists.", .{n}));
    const arn = try fmt(a, arnPrefix ++ "stateMachine:{s}", .{n});
    const created = now(io);
    try db.saveDocument(key, try c.encode(a, .{ .name = n, .stateMachineArn = arn, .description = text(v, "description"), .definition = doc, .roleArn = text(v, "roleArn"), .type = c.str(v, "type") catch "STANDARD", .creationDate = created }));
    return json(a, .{ .stateMachineArn = arn, .creationDate = created });
}

fn choiceMatches(choice: V, input: V, sdk: bool) bool {
    const path = text(choice, "Variable");
    if (path.len == 0 or choice != .object) return false;
    const actual = c.get(input, if (c.starts(path, "$.")) path[2..] else path);
    for ([_]S{ "Equals", "StringEquals", "NumericEquals", "BooleanEquals" }) |op| {
        if (!sdk and !eq(op, "Equals")) continue;
        if (choice.object.get(op)) |want| return switch (want) {
            .string => actual == .string and eq(actual.string, want.string),
            .bool => actual == .bool and actual.bool == want.bool,
            .integer, .float => (c.asFloat(actual) catch return false) == (c.asFloat(want) catch return false),
            else => false,
        };
    }
    if (!sdk and text(choice, "EqualsPath").len != 0) return false;
    if (sdk) inline for (.{ .{ "IsString", actual == .string }, .{ "IsBoolean", actual == .bool }, .{ "IsNumeric", actual == .integer or actual == .float }, .{ "IsNull", actual == .null } }) |pair| {
        if (choice.object.get(pair[0])) |value| return value == .bool and value.bool == pair[1];
    };
    const x = c.asFloat(actual) catch return false;
    for ([_]S{ "GreaterThan", "NumericGreaterThan", "LessThan", "NumericLessThan" }) |op| {
        if (!sdk and c.starts(op, "Numeric")) continue;
        if (choice.object.get(op)) |value| {
            const y = c.asFloat(value) catch return false;
            return if (std.mem.endsWith(u8, op, "GreaterThan")) x > y else x < y;
        }
    }
    return false;
}

const Outcome = struct { status: S = "SUCCEEDED", output: S, end: ?i64 = null };
fn execute(db: *Store, a: A, io: Io, definition: V, input: S, sdk: bool) !Outcome {
    var current = text(definition, "StartAt");
    const states = c.get(definition, "States");
    var value = c.parse(a, input) catch c.object();
    if (value != .object and value != .null) value = c.object();
    for (0..100) |_| {
        const state = c.field(states, current) catch return .{ .status = "FAILED", .output = try fmt(a, "unknown state {s}", .{current}) };
        const kind = text(state, "Type");
        if (eq(kind, "Fail")) {
            return .{ .status = "FAILED", .end = now(io), .output = try c.encode(a, .{ .Error = text(state, "Error"), .Cause = text(state, "Cause") }) };
        }
        if (eq(kind, "Wait")) {
            const seconds = c.asFloat(c.get(state, "Seconds")) catch 0;
            if (seconds > 0) {
                if (seconds > 86400) return error.Invalid;
                try db.wait(io, .fromNanoseconds(@intFromFloat(seconds * 1e9)));
            }
        }
        if (sdk and eq(kind, "Pass")) if (c.field(state, "Result")) |result| {
            value = result;
        } else |_| {};
        if (eq(kind, "Succeed") or c.boolean(state, "End")) return .{ .output = try c.encode(a, value), .end = now(io) };
        if (eq(kind, "Choice")) {
            current = text(state, "Default");
            for (c.array(state, "Choices") catch &.{}) |branch| {
                if (choiceMatches(branch, value, sdk)) {
                    current = text(branch, "Next");
                    break;
                }
            }
        } else if (eq(kind, "Wait") or eq(kind, "Task") or eq(kind, "Parallel") or eq(kind, "Map") or (sdk and eq(kind, "Pass"))) {
            current = text(state, "Next");
        }
    }
    return .{ .status = "FAILED", .output = "execution step limit exhausted" };
}
fn start(db: *Store, a: A, v: V, machine: V, io: Io, sdk: bool) !Response {
    const arn = text(v, "stateMachineArn");
    const n = c.str(v, "name") catch try fmt(a, "exec-{s}", .{try c.uuid(a, io)});
    const id = try fmt(a, arnPrefix ++ "execution:{s}:{s}", .{ if (sdk) text(machine, "name") else arn, n });
    const input = text(v, "input");
    const started = now(io);
    const result = try execute(db, a, io, c.get(machine, "definition"), input, sdk);
    const entry = .{ .executionArn = id, .stateMachineArn = text(machine, "stateMachineArn"), .name = n, .status = result.status, .input = input, .output = result.output, .startDate = started, .endDate = result.end };
    try db.save(try c.join(a, &.{ "exec", if (sdk) id else n }), try c.encode(a, entry));
    return json(a, .{ .executionArn = id, .startDate = started });
}

// Keep the original Go representation on /sfn/. SDK endpoints use text
// definitions, stopDate, and the SDK's named failure fields.
fn executionView(a: A, ex: *V, summary: bool) !void {
    if (ex.* != .object) return error.Invalid;
    if (ex.object.fetchSwapRemove("endDate")) |end| {
        if (end.value != .null) try ex.object.put(a, "stopDate", end.value);
    }
    if (!summary and eq(text(ex.*, "status"), "FAILED")) {
        const output = text(ex.*, "output");
        const details = c.parse(a, output) catch V.null;
        try ex.object.put(a, "error", c.string(c.str(details, "Error") catch "States.Runtime"));
        try ex.object.put(a, "cause", c.string(c.str(details, "Cause") catch output));
        _ = ex.object.swapRemove("output");
    }
}

pub fn handle(db: *Store, a: A, target: S, v: V, io: Io, sdk: bool) !Response {
    if (target.len == 0) return invalid(a, "X-Amz-Target header is required.");
    const op = std.meta.stringToEnum(Operation, target) orelse return invalid(a, try fmt(a, "Unknown target {s}.", .{target}));
    const arn = text(v, "stateMachineArn");
    const key = try c.join(a, &.{ "machine", c.suffix(arn, ':') });
    switch (op) {
        .CreateStateMachine => return create(db, a, v, io),
        .ListStateMachines => {
            const machines = try c.list(db, a, "machine/");
            for (machines) |*machine| {
                if (!sdk) _ = machine.object.swapRemove("type");
                for ([_]S{ "description", "definition", "roleArn" }) |name| _ = machine.object.swapRemove(name);
            }
            if (sdk) return json(a, .{ .stateMachines = machines });
            return json(a, .{ .stateMachines = machines, .nextToken = "" });
        },
        .ListExecutions => {
            var result: std.ArrayList(V) = .empty;
            for (try c.list(db, a, "exec/")) |ex| {
                if (arn.len > 0 and !eq(arn, text(ex, "stateMachineArn"))) continue;
                var summary = ex;
                _ = summary.object.swapRemove("input");
                _ = summary.object.swapRemove("output");
                if (sdk) {
                    const filter = text(v, "statusFilter");
                    if (filter.len > 0 and !eq(filter, text(ex, "status"))) continue;
                    try executionView(a, &summary, true);
                }
                try result.append(a, summary);
            }
            if (sdk) return json(a, .{ .executions = result.items });
            return json(a, .{ .executions = result.items, .nextToken = "" });
        },
        .DescribeExecution, .StopExecution => {
            const id = text(v, "executionArn");
            var k = try c.join(a, &.{ "exec", id });
            if (db.get(k) == null) k = try c.join(a, &.{ "exec", c.suffix(id, ':') });
            var ex = try c.parse(a, db.get(k) orelse return missing(a, "Execution", id));
            if (sdk and !eq(id, text(ex, "executionArn"))) return missing(a, "Execution", id);
            if (op == .DescribeExecution) {
                if (sdk) try executionView(a, &ex, false);
                return json(a, ex);
            }
            const ended = now(io);
            try ex.object.put(a, "status", c.string("ABORTED"));
            try ex.object.put(a, "endDate", .{ .integer = ended });
            try db.save(k, try c.encode(a, ex));
            return json(a, .{ .stopDate = ended });
        },
        .DeleteStateMachine => {
            try db.remove(key);
            return .{ .mime = c.json10 };
        },
        .DescribeStateMachine, .StartExecution => {
            var machine = try c.parse(a, db.get(key) orelse return missing(a, "State Machine", arn));
            if (op == .StartExecution) return start(db, a, v, machine, io, sdk);
            if (sdk) {
                try machine.object.put(a, "status", c.string("ACTIVE"));
                const definition = try c.encode(a, try c.field(machine, "definition"));
                try machine.object.put(a, "definition", c.string(definition));
            } else {
                _ = machine.object.swapRemove("type");
                try machine.object.put(a, "roleArn", c.string(""));
                const projected = try @import("states_definition.zig").view(a, c.get(machine, "definition"));
                try machine.object.put(a, "definition", projected);
            }
            return json(a, machine);
        },
    }
}
