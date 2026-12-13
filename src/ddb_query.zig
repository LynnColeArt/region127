const std = @import("std");
const c = @import("core.zig");
const Table = @import("ddb_table.zig");
const val = @import("ddb_value.zig");
const Condition = @import("ddb_condition.zig");
const paths = @import("ddb_path.zig");
const A = c.A;
const V = c.V;
const S = c.S;
const eq = c.eq;

pub const Index = struct {
    keys: Table.Keys,
    global: bool = false,
    projection: V = .null,

    pub fn resolve(db: *c.Store, a: A, table: Table, req: V) !Index {
        if (!req.object.contains("IndexName")) return .{ .keys = table.primary };
        const name = try c.str(req, "IndexName");
        const desc = try table.description(db, a);
        for (Table.kinds, 0..) |kind, i| {
            for (c.array(desc, kind) catch continue) |idx| {
                if (!eq(c.text(idx, "IndexName"), name)) continue;
                if (i == 0 and c.boolean(req, "ConsistentRead")) return error.ConsistentIndex;
                return .{ .keys = try Table.Keys.read(idx, try c.array(desc, "AttributeDefinitions")), .global = i == 0, .projection = try c.field(idx, "Projection") };
            }
        }
        return error.InvalidIndex;
    }
    fn fields(self: Index, a: A, req: V, primary: Table.Keys) !paths.Projection {
        var p = try paths.Projection.read(a, req);
        const select = c.text(req, "Select");
        const only_projected = eq(select, "ALL_PROJECTED_ATTRIBUTES");
        if (only_projected and self.projection == .null) return error.InvalidSelect;
        if (eq(select, "COUNT") and !p.empty()) return error.InvalidSelect;
        if (eq(select, "SPECIFIC_ATTRIBUTES") and p.empty()) return error.InvalidSelect;
        if (select.len > 0 and !only_projected and !eq(select, "ALL_ATTRIBUTES") and !eq(select, "SPECIFIC_ATTRIBUTES") and !eq(select, "COUNT")) return error.InvalidSelect;
        if (!p.empty() or (!self.global and !only_projected)) return p;
        const t = try c.str(self.projection, "ProjectionType");
        if (eq(t, "ALL")) return p;
        for (self.keys.names ++ primary.names) |name| {
            if (name.len > 0 and !p.keys.contains(name)) try p.add(a, try paths.root(a, name));
        }
        if (eq(t, "INCLUDE")) for (try c.array(self.projection, "NonKeyAttributes")) |name| {
            if (name != .string) return error.InvalidProjection;
            if (!p.keys.contains(name.string)) try p.add(a, try paths.root(a, name.string));
        };
        return p;
    }
};

const Row = struct {
    data: S,
    keys: [4]V = @splat(.null),
    // The primary key breaks ties between identical secondary index keys.
    fn read(a: A, bytes: S, item: V, names: [4]S) !Row {
        var row = Row{ .data = bytes };
        for (names, 0..) |name, i| {
            if (name.len == 0) continue;
            const v = c.get(item, name);
            if (v == .null) continue;
            const k = try val.kind(v);
            if (!k.scalar()) return error.InvalidKey;
            row.keys[i] = try val.wrap(a, k, c.string(try a.dupe(u8, try c.str(v, @tagName(k)))));
        }
        return row;
    }
    fn before(descending: bool, x: Row, y: Row) bool {
        for (x.keys, y.keys) |lhs, rhs| {
            const order = (val.compare(lhs, rhs) catch null) orelse continue;
            if (order != .eq) return if (descending) order == .gt else order == .lt;
        }
        return false;
    }
};

pub fn run(db: *c.Store, a: A, table: Table, req: V, scan: bool) !c.Response {
    const index = try Index.resolve(db, a, table, req);
    const keys = index.keys;
    const condition = try Condition.read(a, req, "KeyConditionExpression", "KeyConditions");
    const filter = try Condition.read(a, req, "FilterExpression", if (scan) "ScanFilter" else "QueryFilter");
    if (!scan) {
        try condition.validateKeys(a, keys.names, keys.types);
        try filter.validateFilter(keys.names);
    } else if (condition.program.items.len > 0) return error.InvalidExpression;
    const projection = try index.fields(a, req, table.primary);
    const count_only = eq(c.text(req, "Select"), "COUNT");
    const limit = c.optionalNumber(req, "Limit", std.math.maxInt(usize), std.math.maxInt(i32)) catch return error.InvalidLimit;
    const direction = req.object.get("ScanIndexForward") orelse V{ .bool = true };
    if (direction != .bool) return error.InvalidDirection;
    const reverse = !direction.bool;
    const names = keys.names ++ if (index.projection != .null) table.primary.names else [2]S{ "", "" };
    var start: ?Row = null;
    if (req.object.get("ExclusiveStartKey")) |key| {
        _ = try keys.values(a, key, index.projection == .null);
        start = try Row.read(a, "", key, names);
    }
    // Temporary documents are discarded between rows. The sorted list
    // retains only the ordered key columns and a reference to stored bytes.
    var scratch = std.heap.ArenaAllocator.init(c.heap);
    defer scratch.deinit();
    const temp = scratch.allocator();
    var rows: std.ArrayList(Row) = .empty;
    const prefix = try c.join(a, &.{ "item", table.name, "" });
    var it = db.map.iterator();
    while (it.next()) |entry| {
        if (!c.starts(entry.key_ptr.*, prefix)) continue;
        defer _ = scratch.reset(.{ .retain_with_limit = 65536 });
        const raw = entry.value_ptr.data;
        const item = try c.parse(temp, raw);
        if (c.get(item, keys.names[0]) == .null or (keys.names[1].len != 0 and c.get(item, keys.names[1]) == .null)) continue;
        if (!try condition.matches(temp, item)) continue;
        const row = try Row.read(a, raw, item, names);
        if (start) |cursor| if (!Row.before(reverse, cursor, row)) continue;
        try rows.append(a, row);
    }
    std.mem.sort(Row, rows.items, reverse, Row.before);
    var items = val.list(a);
    var count: usize = 0;
    var scanned: usize = 0;
    var bytes: usize = 0;
    for (rows.items) |row| {
        if (scanned == limit or (scanned != 0 and bytes + row.data.len > 1024 * 1024)) break;
        bytes += row.data.len;
        scanned += 1;
        const item = try c.parse(a, row.data);
        if (!try filter.matches(a, item)) continue;
        count += 1;
        if (!count_only) try items.array.append(try projection.project(a, item));
    }
    var out = c.object();
    try out.object.put(a, "Count", .{ .integer = @intCast(count) });
    try out.object.put(a, "ScannedCount", .{ .integer = @intCast(scanned) });
    if (items.array.items.len != 0) try out.object.put(a, "Items", items);
    if (scanned > 0 and scanned < rows.items.len) {
        const last = rows.items[scanned - 1];
        var lek = c.object();
        for (names, last.keys) |name, v| if (name.len > 0) {
            try lek.object.put(a, name, v);
        };
        try out.object.put(a, "LastEvaluatedKey", lek);
    }
    return c.json(a, out);
}
