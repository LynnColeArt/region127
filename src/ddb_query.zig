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

const Decimal = @import("ddb_decimal.zig");

// Only keep scalar keys, not JSON objects, while sorting. Parse numeric
// keys once so every comparison is exact without reparsing the decimal.
const SortKey = struct {
    kind: val.Kind = .S,
    raw: S = "",
    number: ?*const Decimal = null,

    fn read(a: A, v: V) !SortKey {
        const k = try val.kind(v);
        if (!k.scalar()) return error.InvalidKey;
        const raw = try c.str(v, @tagName(k));
        var key = SortKey{ .kind = k, .raw = try a.dupe(u8, raw) };
        if (k == .N) {
            const number = try a.create(Decimal);
            number.* = try Decimal.parse(raw);
            key.number = number;
        }
        return key;
    }

    fn compare(x: SortKey, y: SortKey) std.math.Order {
        if (x.raw.len == 0 or y.raw.len == 0 or x.kind != y.kind) return .eq;
        if (x.kind == .N) return x.number.?.order(y.number.?.*);
        return val.scalarOrder(x.kind, x.raw, y.raw) catch unreachable;
    }
};

const Row = struct {
    data: S,
    keys: [4]SortKey = @splat(.{}),

    // The primary key breaks ties between identical secondary index keys.
    fn read(a: A, bytes: S, item: V, names: [4]S) !Row {
        var row = Row{ .data = bytes };
        for (names, 0..) |name, i| {
            if (name.len == 0) continue;
            const v = c.get(item, name);
            if (v != .null) row.keys[i] = try SortKey.read(a, v);
        }
        return row;
    }
    fn before(descending: bool, x: Row, y: Row) bool {
        for (x.keys, y.keys) |lhs, rhs| {
            const order = lhs.compare(rhs);
            if (order != .eq) return if (descending) order == .gt else order == .lt;
        }
        return false;
    }
};

// A plain query can copy an entire stored item directly into the response.
// Items are encoded by our writer or validated during snapshot restore.
const Item = union(enum) {
    encoded: S,
    projected: V,

    pub fn jsonStringify(self: Item, writer: *std.json.Stringify) !void {
        switch (self) {
            .encoded => |raw| {
                try writer.beginWriteRaw();
                try writer.writer.writeAll(raw);
                writer.endWriteRaw();
            },
            .projected => |v| try writer.write(v),
        }
    }
};

pub fn run(db: *c.Store, a: A, table: Table, req: V, scan: bool) !c.Response {
    const index = try Index.resolve(db, a, table, req);
    const keys = index.keys;
    const condition = try Condition.read(a, req, "KeyConditionExpression", "KeyConditions");
    const filter = try Condition.read(a, req, "FilterExpression", if (scan) "ScanFilter" else "QueryFilter");
    if (!scan) {
        try condition.validateKeys(a, keys.names, keys.types);
        if (filter.filterKey(keys.names)) |name| {
            return @import("dynamodb.zig").invalid(a, try c.fmt(a, "Filter Expression can only contain non-primary key attributes: Primary key attribute: {s}", .{name}));
        }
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
    var items: std.ArrayList(Item) = .empty;
    var count: usize = 0;
    var scanned: usize = 0;
    var bytes: usize = 0;
    for (rows.items) |row| {
        if (scanned == limit or (scanned != 0 and bytes + row.data.len > 1024 * 1024)) break;
        bytes += row.data.len;
        scanned += 1;
        if (filter.program.items.len == 0 and (count_only or projection.empty())) {
            count += 1;
            if (!count_only) try items.append(a, .{ .encoded = row.data });
        } else {
            const item = try c.parse(a, row.data);
            if (!try filter.matches(a, item)) continue;
            count += 1;
            if (!count_only) try items.append(a, .{ .projected = try projection.project(a, item) });
        }
    }
    var last_key: ?V = null;
    if (scanned > 0 and scanned < rows.items.len) {
        const last = rows.items[scanned - 1];
        var lek = c.object();
        for (names, last.keys) |name, key| if (name.len > 0 and key.raw.len > 0) {
            try lek.object.put(a, name, try val.wrap(a, key.kind, c.string(key.raw)));
        };
        last_key = lek;
    }
    return c.toJson(a, .{
        .Count = count,
        .ScannedCount = scanned,
        .Items = if (items.items.len != 0) items.items else null,
        .LastEvaluatedKey = last_key,
    });
}
