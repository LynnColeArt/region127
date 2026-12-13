// Tag keys are scoped to a resource ARN. Keep the local table and index
// segments first so a drop never leaves tags behind on a recreated resource.
const std = @import("std");
const c = @import("core.zig");
const Table = @import("ddb_table.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const eq = c.eq;

pub const Resource = struct {
    table: S,
    index: S = "",
    arn: S,

    pub fn parse(a: A, raw: S) !Resource {
        var parts = std.mem.splitScalar(u8, std.mem.trim(u8, raw, " \t\r\n"), ':');
        if (!eq(parts.first(), "arn")) return error.InvalidArn;
        const partition = parts.next() orelse return error.InvalidArn;
        if (partition.len == 0 or !std.ascii.eqlIgnoreCase(parts.next() orelse "", "dynamodb")) return error.InvalidArn;
        const region = parts.next() orelse return error.InvalidArn;
        const account = parts.next() orelse return error.InvalidArn;
        if (region.len == 0 or account.len != 12) return error.InvalidArn;
        for (account) |b| if (!std.ascii.isDigit(b)) return error.InvalidArn;
        const resource = parts.next() orelse return error.InvalidArn;
        if (parts.next() != null) return error.InvalidArn;
        var segments = std.mem.splitScalar(u8, resource, '/');
        if (!eq(segments.first(), "table")) return error.InvalidArn;
        const table = segments.next() orelse return error.InvalidArn;
        if (table.len == 0) return error.InvalidArn;
        var index: S = "";
        if (segments.next()) |part| {
            if (!eq(part, "index")) return error.InvalidArn;
            index = segments.next() orelse return error.InvalidArn;
            if (index.len == 0 or segments.next() != null) return error.InvalidArn;
        }
        return .{
            .table = table,
            .index = index,
            .arn = try c.fmt(a, "arn:{s}:dynamodb:{s}:{s}:{s}", .{ try std.ascii.allocLowerString(a, partition), region, account, resource }),
        };
    }

    fn key(self: Resource, a: A) !S {
        return c.join(a, &.{ "ddb_tags", self.table, self.index, self.arn });
    }

    fn check(self: Resource, db: *c.Store, a: A) !void {
        const table = try Table.load(db, a, self.table);
        if (self.index.len == 0) return;
        const desc = try table.description(db, a);
        for (Table.kinds) |kind| {
            for (c.array(desc, kind) catch continue) |idx| {
                if (eq(self.index, c.text(idx, "IndexName"))) return;
            }
        }
        return error.MissingTable;
    }
};

pub fn drop(db: *c.Store, a: A, table: S, index: ?S) !void {
    const prefix = if (index) |name| try c.join(a, &.{ "ddb_tags", table, name, "" }) else try c.join(a, &.{ "ddb_tags", table, "" });
    try c.removePrefix(db, a, prefix);
}

fn merge(a: A, tags: *V, additions: []const V) !void {
    if (additions.len == 0 or additions.len > 50) return error.InvalidTags;
    var seen = std.StringHashMap(void).init(a);
    for (additions) |tag| {
        const k = try c.str(tag, "Key");
        const v = try c.field(tag, "Value");
        if (k.len > 128 or std.ascii.startsWithIgnoreCase(k, "aws:") or v != .string or v.string.len > 256) return error.InvalidTags;
        if ((try seen.getOrPut(k)).found_existing) return error.InvalidTags;
        try tags.object.put(a, k, v);
    }
    if (tags.object.count() > 50) return error.InvalidTags;
}

pub fn attach(db: *c.Store, a: A, arn: S, additions: []const V) !void {
    if (additions.len == 0) return;
    const resource = try Resource.parse(a, arn);
    var tags = c.object();
    try merge(a, &tags, additions);
    try db.save(try resource.key(a), try c.encode(a, tags));
}

pub fn handle(db: *c.Store, a: A, op: S, req: V) !c.Response {
    const resource = try Resource.parse(a, c.text(req, "ResourceArn"));
    try resource.check(db, a);
    const key = try resource.key(a);
    var tags = if (db.get(key)) |data| try c.parse(a, data) else c.object();
    if (tags != .object) return error.InvalidTags;
    if (eq(op, "ListTagsOfResource")) {
        const names = try a.dupe(S, tags.object.keys());
        std.mem.sort(S, names, {}, c.Store.less);
        const Tag = struct { Key: S, Value: S };
        const list = try a.alloc(Tag, names.len);
        for (names, list) |name, *tag| {
            const v = try c.field(tags, name);
            if (v != .string) return error.InvalidTags;
            tag.* = .{ .Key = name, .Value = v.string };
        }
        return c.json(a, .{ .Tags = list });
    }
    if (eq(op, "TagResource")) {
        try merge(a, &tags, try c.array(req, "Tags"));
    } else {
        const removals = try c.array(req, "TagKeys");
        if (removals.len == 0) return error.InvalidTags;
        for (removals) |name| {
            if (name != .string or name.string.len == 0 or name.string.len > 128) return error.InvalidTags;
            _ = tags.object.swapRemove(name.string);
        }
    }
    if (tags.object.count() == 0) try db.remove(key) else try db.save(key, try c.encode(a, tags));
    return c.empty();
}
