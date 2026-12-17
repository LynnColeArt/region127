//! EventBridge target validation, insertion-ordered upserts and input templates.
const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const Response = c.Response;
const Store = c.Store;
const fmt = c.fmt;
const text = c.text;
const eq = c.eq;
const get = c.get;
const limit = 5;

pub fn fault(a: A, comptime code: S, message: S) !Response {
    return c.fault(a, "com.amazonaws.awsevents#" ++ code, message);
}
fn validPath(path: S) bool {
    if (!c.starts(path, "$")) return false;
    for (path[1..]) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "._-[]\"'", ch) == null) return false;
    return true;
}
fn pathValue(event: V, path: S) ?V {
    if (!validPath(path)) return null;
    var node = event;
    var i: usize = 1;
    while (i < path.len) {
        if (path[i] == '.') {
            i += 1;
            const start = i;
            while (i < path.len and path[i] != '.' and path[i] != '[') i += 1;
            if (i == start) return null;
            node = c.field(node, path[start..i]) catch return null;
        } else if (path[i] == '[') {
            const end = std.mem.findScalarPos(u8, path, i + 1, ']') orelse return null;
            const index = path[i + 1 .. end];
            if (index.len >= 2 and (index[0] == '"' or index[0] == '\'') and index[0] == index[index.len - 1]) {
                node = c.field(node, index[1 .. index.len - 1]) catch return null;
            } else {
                const n = std.fmt.parseInt(usize, index, 10) catch return null;
                if (node != .array or n >= node.array.items.len) return null;
                node = node.array.items[n];
            }
            i = end + 1;
        } else return null;
    }
    return node;
}

const Placeholder = struct { start: usize, end: usize, name: S };
fn placeholder(template: S, offset: usize) ?Placeholder {
    var i = offset;
    while (i < template.len) {
        if (template[i] != '<') {
            i += 1;
            continue;
        }
        const first = i + 1;
        i = first;
        while (i < template.len and (std.ascii.isAlphanumeric(template[i]) or template[i] == '_' or template[i] == '-')) i += 1;
        if (i > first and i < template.len and template[i] == '>') return .{ .start = first - 1, .end = i + 1, .name = template[first..i] };
    }
    return null;
}
fn invalid(a: A, t: V) !?S {
    const id = text(t, "Id");
    if (id.len == 0 or id.len > 64) return "parameter Id is invalid.";
    for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '-' and ch != '_') return "parameter Id is invalid.";
    if (!c.starts(text(t, "Arn"), "arn:")) return "parameter Arn is invalid.";
    const input = text(t, "Input");
    const path = text(t, "InputPath");
    const tr = get(t, "InputTransformer");
    if ((input.len > 0 and path.len > 0) or (tr != .null and (input.len > 0 or path.len > 0))) return "only one of Input, InputPath or InputTransformer may be set.";
    if (input.len > 0) _ = c.parse(a, input) catch return "parameter Input must be valid JSON.";
    if (path.len > 0 and !validPath(path)) return "parameter InputPath is invalid.";
    if (tr != .null) {
        const template = text(tr, "InputTemplate");
        if (template.len == 0) return "parameter InputTemplate is required.";
        const paths = get(tr, "InputPathsMap");
        if (paths == .object) {
            for (paths.object.values()) |value| if (value != .string or !validPath(value.string)) return "parameter InputPathsMap is invalid.";
        } else if (paths != .null) return "parameter InputPathsMap is invalid.";
        var pos: usize = 0;
        while (placeholder(template, pos)) |ph| {
            if (get(paths, ph.name) != .string) return try fmt(a, "parameter InputTemplate has an unresolvable placeholder <{s}>.", .{ph.name});
            pos = ph.end;
        }
    }
    const partition = text(get(t, "KinesisParameters"), "PartitionKeyPath");
    if (partition.len > 0 and !validPath(partition)) return "parameter PartitionKeyPath is invalid.";
    const retry = get(t, "RetryPolicy");
    const age = get(retry, "MaximumEventAgeInSeconds");
    if (age != .null and (age != .integer or (age.integer != 0 and (age.integer < 60 or age.integer > 86400)))) return "parameter MaximumEventAgeInSeconds is invalid.";
    const retries = get(retry, "MaximumRetryAttempts");
    if (retries != .null and (retries != .integer or retries.integer < 0 or retries.integer > 185)) return "parameter MaximumRetryAttempts is invalid.";
    const dead = text(get(t, "DeadLetterConfig"), "Arn");
    if (dead.len != 0 and !c.starts(dead, "arn:")) return "parameter DeadLetterConfig.Arn is invalid.";
    return null;
}

fn inputFor(a: A, target: V, event: V, raw: S) !?S {
    const input = text(target, "Input");
    if (input.len > 0) return input;
    const path = text(target, "InputPath");
    if (path.len > 0) return try c.encode(a, pathValue(event, path) orelse return null);
    const tr = get(target, "InputTransformer");
    if (tr == .null) return raw;
    const template = text(tr, "InputTemplate");
    const paths = get(tr, "InputPathsMap");
    var out: std.Io.Writer.Allocating = .init(a);
    var pos: usize = 0;
    while (placeholder(template, pos)) |ph| {
        try out.writer.writeAll(template[pos..ph.start]);
        const val = pathValue(event, text(paths, ph.name)) orelse V.null;
        const part = switch (val) {
            .null => "",
            .string => val.string,
            else => try c.encode(a, val),
        };
        if (out.written().len + part.len > 16 * 1024 * 1024) return null;
        try out.writer.writeAll(part);
        pos = ph.end;
    }
    try out.writer.writeAll(template[pos..]);
    return out.written();
}

fn read(db: *Store, a: A, key: S) ![]const V {
    const raw = db.get(key) orelse return &.{};
    const values = try c.parse(a, raw);
    if (values != .array) return error.Invalid;
    return values.array.items;
}
pub fn deliver(db: *Store, a: A, io: std.Io, key: S, event: V, body: S) !void {
    for (try read(db, a, key)) |target| {
        const arn = text(target, "Arn");
        if (!c.starts(arn, "arn:aws:sqs:")) continue;
        const name = c.suffix(arn, ':');
        const input = try inputFor(a, target, event, body) orelse continue;
        // Targets fail independently, like the best-effort misses elsewhere:
        // one unhealthy destination neither blocks its siblings nor keeps a
        // tick from advancing its bucket. Allocation failures still abort the
        // whole bucket, which retries on a later request.
        @import("sqs.zig").deliver(db, a, io, name, input) catch |err| switch (err) {
            error.OutOfMemory, error.StoreFull, error.Canceled => return err,
            else => std.log.scoped(.eventbridge).warn("target {s}: delivery failed with {s}", .{ arn, @errorName(err) }),
        };
    }
}
const Failed = struct { TargetId: S, ErrorCode: S, ErrorMessage: S };
fn indexOf(items: []const V, id: S) ?usize {
    for (items, 0..) |item, i| if (eq(text(item, "Id"), id)) return i;
    return null;
}
pub fn manage(db: *Store, a: A, key: S, op: S, v: V) !Response {
    const existing = try read(db, a, key);
    if (eq(op, "ListTargetsByRule")) {
        const offset = @min(existing.len, std.fmt.parseInt(usize, text(v, "NextToken"), 10) catch 0);
        const size = c.number(v, "Limit", 1, 100) catch 100;
        const end = @min(existing.len, offset + size);
        return c.toJson(a, .{ .Targets = existing[offset..end], .NextToken = if (end < existing.len) try c.encode(a, end) else null });
    }
    var items: std.ArrayList(V) = .empty;
    try items.appendSlice(a, existing);
    var failures: std.ArrayList(Failed) = .empty;
    if (eq(op, "PutTargets")) {
        const entries = c.array(v, "Targets") catch &.{};
        if (entries.len == 0) return fault(a, "ValidationException", "Targets is required.");
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (entries) |entry| {
            const id = text(entry, "Id");
            if (try invalid(a, entry)) |issue| {
                try failures.append(a, .{ .TargetId = id, .ErrorCode = "InvalidParameterException", .ErrorMessage = if (entry == .null) "Target must not be null." else try fmt(a, "Target {s} is not valid: {s}", .{ id, issue }) });
                continue;
            }
            if ((try seen.getOrPut(a, id)).found_existing) continue;
            if (indexOf(items.items, id)) |i| items.items[i] = entry else try items.append(a, entry);
            if (items.items.len > limit) return fault(a, "LimitExceededException", "At most 5 targets can be attached to a rule.");
        }
    } else {
        const ids = c.array(v, "Ids") catch &.{};
        if (ids.len == 0) return fault(a, "ValidationException", "Ids is required.");
        for (ids) |val| {
            if (val != .string) return fault(a, "ValidationException", "Invalid target Id.");
            const id = val.string;
            if (indexOf(items.items, id)) |i| {
                _ = items.orderedRemove(i);
            } else try failures.append(a, .{ .TargetId = id, .ErrorCode = "ResourceNotFoundException", .ErrorMessage = try fmt(a, "Target {s} not found.", .{id}) });
        }
    }
    if (items.items.len == 0) try db.remove(key) else try db.saveDocument(key, try c.encode(a, items.items));
    return c.json(a, .{ .FailedEntryCount = failures.items.len, .FailedEntries = failures.items });
}
