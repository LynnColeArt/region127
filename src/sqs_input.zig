//! Map both Query parameters and AmazonSQS JSON requests to one representation.
const std = @import("std");
const c = @import("core.zig");
const S = c.S;
const A = c.A;
const eq = c.eq;
const fmt = c.fmt;
const V = c.V;
pub const Action = enum {
    CreateQueue,
    GetQueueUrl,
    GetQueueAttributes,
    SetQueueAttributes,
    ListQueues,
    PurgeQueue,
    DeleteQueue,
    SendMessage,
    ReceiveMessage,
    DeleteMessage,
    ChangeMessageVisibility,
};
pub const Setting = struct { name: S, value: S };
pub const Queue = struct {
    visibility: i64 = 30,
    delay: i64 = 0,
    wait_time: i64 = 0,
    created: i64 = 0,
    modified: i64 = 0,
    settings: []const Setting = &.{},
};
pub const Attribute = struct {
    name: S,
    kind: S,
    value: S,
    pub fn transport(self: Attribute) S {
        var parts = std.mem.splitScalar(u8, self.kind, '.');
        return parts.first();
    }
    pub fn less(_: void, x: Attribute, y: Attribute) bool {
        return std.mem.lessThan(u8, x.name, y.name);
    }
};
pub const Form = struct {
    a: A,
    values: std.StringHashMapUnmanaged(S) = .empty,
    pub fn read(self: *Form, raw: S) !void {
        var parts = std.mem.splitScalar(u8, raw, '&');
        while (parts.next()) |part| {
            if (part.len == 0) continue;
            var pair = std.mem.splitScalar(u8, part, '=');
            const name = try c.decode(self.a, pair.first(), true);
            const value = try c.decode(self.a, pair.rest(), true);
            if (!@import("s3_xml.zig").validText(name) or !@import("s3_xml.zig").validText(value)) return error.Invalid;
            if (self.values.count() >= 8192) return error.Invalid;
            const entry = try self.values.getOrPut(self.a, name);
            if (!entry.found_existing) entry.value_ptr.* = value;
        }
    }
    pub fn get(self: Form, name: S) S {
        return self.values.get(name) orelse "";
    }
    pub fn integer(self: Form, name: S, default: i64, min: i64, max: i64) i64 {
        const raw = self.values.get(name) orelse return default;
        return std.math.clamp(std.fmt.parseInt(i64, raw, 10) catch 0, min, max);
    }
    pub fn configure(self: Form, queue: *Queue) !void {
        var attrs: std.StringArrayHashMapUnmanaged(S) = .empty;
        for (queue.settings) |pair| try attrs.put(self.a, pair.name, pair.value);
        for (1..self.values.count() + 1) |i| {
            const name = self.get(try fmt(self.a, "Attribute.{d}.Name", .{i}));
            if (name.len == 0) break;
            const value = self.get(try fmt(self.a, "Attribute.{d}.Value", .{i}));
            try attrs.put(self.a, name, value);
            const n = std.fmt.parseInt(i64, value, 10) catch continue;
            if (eq(name, "VisibilityTimeout")) queue.visibility = std.math.clamp(n, 0, 43200);
            if (eq(name, "DelaySeconds")) queue.delay = std.math.clamp(n, 0, 900);
            if (eq(name, "ReceiveMessageWaitTimeSeconds")) queue.wait_time = std.math.clamp(n, 0, 20);
        }
        const result = try self.a.alloc(Setting, attrs.count());
        for (result, attrs.keys(), attrs.values()) |*pair, name, value| pair.* = .{ .name = name, .value = value };
        queue.settings = result;
    }
    fn setField(self: *Form, name: S, value: S) !void {
        if (self.values.count() >= 8192) return error.Invalid;
        try self.values.put(self.a, name, value);
    }
    pub fn readJson(self: *Form, op: S, raw: S) !void {
        const req = try c.parse(self.a, raw);
        if (req != .object) return error.Invalid;
        var it = req.object.iterator();
        while (it.next()) |kv| {
            const name = kv.key_ptr.*;
            const value = kv.value_ptr.*;
            if (eq(name, "Attributes") or eq(name, "MessageAttributes")) {
                if (value != .object) return error.Invalid;
                var members = value.object.iterator();
                var i: usize = 1;
                while (members.next()) |pair| : (i += 1) {
                    if (eq(name, "Attributes")) {
                        if (pair.value_ptr.* != .string) return error.Invalid;
                        try self.setField(try fmt(self.a, "Attribute.{d}.Name", .{i}), pair.key_ptr.*);
                        try self.setField(try fmt(self.a, "Attribute.{d}.Value", .{i}), pair.value_ptr.string);
                    } else {
                        try self.setField(try fmt(self.a, "MessageAttribute.{d}.Name", .{i}), pair.key_ptr.*);
                        for ([_]S{ "DataType", "StringValue", "BinaryValue" }) |field| {
                            const v = c.get(pair.value_ptr.*, field);
                            if (v == .string) try self.setField(try fmt(self.a, "MessageAttribute.{d}.Value.{s}", .{ i, field }), v.string);
                        }
                    }
                }
            } else if (eq(name, "MessageAttributeNames") or eq(name, "AttributeNames") or eq(name, "MessageSystemAttributeNames")) {
                if (value != .array) return error.Invalid;
                for (value.array.items, 1..) |v, i| {
                    if (v != .string) return error.Invalid;
                    try self.setField(try fmt(self.a, "{s}.{d}", .{ if (eq(name, "MessageAttributeNames")) @as(S, "MessageAttributeName") else "AttributeName", i }), v.string);
                }
            } else if (value == .string) {
                try self.setField(name, value.string);
            } else if (value == .integer) try self.setField(name, try c.encode(self.a, value));
        }
        try self.setField("Action", op);
    }
    pub fn filter(self: Form, prefix: S) !Filter {
        var set: Filter = .empty;
        for (1..self.values.count() + 1) |i| {
            const name = self.get(try fmt(self.a, "{s}.{d}", .{ prefix, i }));
            if (name.len == 0) break;
            if (eq(name, "All")) return .empty;
            try set.put(self.a, name, {});
        }
        return set;
    }
    pub fn attributes(self: Form) ![]Attribute {
        var items: std.StringHashMapUnmanaged(Attribute) = .empty;
        var it = self.values.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            if (!c.starts(key, "MessageAttribute.") or !std.mem.endsWith(u8, key, ".Name")) continue;
            const name = e.value_ptr.*;
            if (name.len == 0) continue;
            const base = key[0 .. key.len - ".Name".len];
            // Flocigo collects numeric indices, then looks up each with its
            // canonical spelling. A gap is fine, but 001 and partial names are ignored.
            if (base.len <= "MessageAttribute.".len) continue;
            const index = base["MessageAttribute.".len..];
            const n = std.fmt.parseInt(i64, index, 10) catch continue;
            var buffer: [20]u8 = undefined;
            if (!eq(index, try std.fmt.bufPrint(&buffer, "{d}", .{n}))) continue;
            const data_type = self.get(try fmt(self.a, "{s}.Value.DataType", .{base}));
            const kind = if (data_type.len == 0) "String" else data_type;
            const binary = eq(kind, "Binary") or c.starts(kind, "Binary.");
            var value = self.get(try fmt(self.a, "{s}.Value.{s}Value", .{ base, if (binary) "Binary" else "String" }));
            if (binary) {
                const decoded = c.unbase64(self.a, value) catch "";
                value = try c.base64(self.a, decoded);
            }
            try items.put(self.a, name, .{ .name = name, .kind = kind, .value = value });
        }
        const result = try self.a.alloc(Attribute, items.count());
        var vals = items.valueIterator();
        for (result) |*attr| attr.* = vals.next().?.*;
        std.mem.sort(Attribute, result, {}, Attribute.less);
        return result;
    }
};
pub const Filter = std.StringHashMapUnmanaged(void);
