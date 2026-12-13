// A compact primary key descriptor keeps the GetItem path independent of
// the number of secondary indexes. The full description lives separately.
const std = @import("std");
const c = @import("core.zig");
const dates = @import("dates.zig");
const val = @import("ddb_value.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const Store = c.Store;
const eq = c.eq;
const Table = @This();

name: S,
primary: Keys,
pub const Keys = struct {
    names: [2]S = .{ "", "" },
    types: [2]?val.Kind = .{ null, null },
    indexed: bool = false,

    pub fn read(schema: V, defs: []const V) !Keys {
        var keys = Keys{};
        for (try c.array(schema, "KeySchema")) |part| {
            const t = try c.str(part, "KeyType");
            const i: usize = if (eq(t, "HASH")) 0 else if (eq(t, "RANGE")) 1 else return error.InvalidSchema;
            if (keys.names[i].len != 0) return error.InvalidSchema;
            const name = try c.str(part, "AttributeName");
            keys.names[i] = name;
            for (defs) |def| {
                if (!eq(name, c.text(def, "AttributeName"))) continue;
                keys.types[i] = std.meta.stringToEnum(val.Kind, c.text(def, "AttributeType")) orelse return error.InvalidSchema;
                break;
            } else return error.InvalidSchema;
        }
        if (keys.names[0].len == 0 or eq(keys.names[0], keys.names[1])) return error.InvalidSchema;
        return keys;
    }
    pub fn values(self: Keys, a: A, item: V, exact: bool) ![2]V {
        if (item != .object) return error.InvalidKey;
        if (exact and item.object.count() != (if (self.names[1].len == 0) @as(usize, 1) else 2)) return error.InvalidKey;
        var output = [_]V{ .null, .null };
        for (self.names, 0..) |key, i| {
            if (key.len == 0) continue;
            output[i] = val.key(a, c.get(item, key), self.types[i], if (i == 0) 2048 else 1024) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return error.InvalidKey,
            };
        }
        return output;
    }
    pub fn extract(self: Keys, a: A, item: V, out: *V) !void {
        for (self.names) |key| if (key.len > 0) {
            try out.object.put(a, key, try c.field(item, key));
        };
    }
};
pub const kinds = [_]S{ "GlobalSecondaryIndexes", "LocalSecondaryIndexes" };
pub fn tableName(req: V) !S {
    const name = c.nameOf(req, "TableName") catch return error.InvalidTable;
    if (name.len < 3 or name.len > 255) return error.InvalidTable;
    return name;
}
pub fn load(db: *Store, a: A, name: S) !Table {
    const raw = db.get(try c.join(a, &.{ "ddb", name })) orelse return error.MissingTable;
    const primary = if (c.starts(raw, "[")) Keys{ .names = try std.json.parseFromSliceLeaky([2]S, a, raw, .{}) } else try std.json.parseFromSliceLeaky(Keys, a, raw, .{});
    if (primary.names[0].len == 0 or eq(primary.names[0], primary.names[1])) return error.InvalidSchema;
    return .{ .name = name, .primary = primary };
}
pub fn id(self: Table, a: A, item: V, exact: bool) !S {
    const parts = try self.primary.values(a, item, exact);
    return c.join(a, &.{ "item", self.name, try c.encode(a, parts) });
}
pub fn description(self: Table, db: *Store, a: A) !V {
    const bytes = db.get(try c.join(a, &.{ "schema", self.name })) orelse {
        // Snapshots created before typed key descriptors only have key names.
        var schema = val.list(a);
        for (self.primary.names, 0..) |key, i| if (key.len > 0) {
            try schema.array.append(try c.from(a, .{ .KeyType = if (i == 0) @as(S, "HASH") else "RANGE", .AttributeName = key }));
        };
        return c.from(a, .{ .TableName = self.name, .TableStatus = "ACTIVE", .KeySchema = schema });
    };
    return c.parse(a, bytes);
}
pub fn checkIndexes(self: Table, db: *Store, a: A, item: V) !void {
    if (!self.primary.indexed) return;
    try validateIndexKeys(a, try self.description(db, a), item);
}
pub fn validateIndexKeys(a: A, desc: V, item: V) !void {
    if (item != .object) return error.InvalidKey;
    for (kinds) |kind| {
        for (c.array(desc, kind) catch continue) |idx| {
            const keys = try Keys.read(idx, try c.array(desc, "AttributeDefinitions"));
            for (keys.names, 0..) |key, i| {
                if (key.len != 0 and item.object.contains(key)) _ = try val.key(a, c.get(item, key), keys.types[i], if (i == 0) 2048 else 1024);
            }
        }
    }
}

pub fn capacities(a: A, request: V, on_demand: bool) !V {
    var read: usize = 0;
    var write: usize = 0;
    if (request != .null) {
        read = try c.number(request, "ReadCapacityUnits", 0, std.math.maxInt(i64));
        write = try c.number(request, "WriteCapacityUnits", 0, std.math.maxInt(i64));
    }
    if (on_demand) {
        if (read > 0 or write > 0) return error.InvalidCapacity;
        return c.from(a, .{ .NumberOfDecreasesToday = 0 });
    }
    return c.from(a, .{ .NumberOfDecreasesToday = 0, .ReadCapacityUnits = read, .WriteCapacityUnits = write });
}
fn projection(a: A, req: V) !V {
    const raw = try c.field(req, "Projection");
    if (raw != .object) return error.InvalidProjection;
    const t = c.str(raw, "ProjectionType") catch "ALL";
    if (eq(t, "INCLUDE")) {
        const attrs = try c.array(raw, "NonKeyAttributes");
        if (attrs.len == 0) return error.InvalidProjection;
        for (attrs) |attr| if (attr != .string or attr.string.len == 0) return error.InvalidProjection;
        return c.from(a, .{ .ProjectionType = t, .NonKeyAttributes = attrs });
    }
    if (!eq(t, "ALL") and !eq(t, "KEYS_ONLY")) return error.InvalidProjection;
    return c.from(a, .{ .ProjectionType = t });
}

pub fn validateDefinitions(a: A, defs: []const V) !void {
    var seen = std.StringHashMap(void).init(a);
    if (defs.len > 256) return error.InvalidSchema;
    for (defs) |def| {
        const attr = try c.str(def, "AttributeName");
        const t = std.meta.stringToEnum(val.Kind, try c.str(def, "AttributeType")) orelse return error.InvalidSchema;
        if (!t.scalar() or (try seen.getOrPut(attr)).found_existing) return error.InvalidSchema;
    }
}

pub fn settings(a: A, desc: *V, req: V, ms: i64) !void {
    if (req.object.get("DeletionProtectionEnabled")) |enabled| {
        if (enabled != .bool) return error.InvalidProtection;
        try desc.object.put(a, "DeletionProtectionEnabled", enabled);
    }
    const stream = req.object.get("StreamSpecification") orelse return;
    const enabled = try c.field(stream, "StreamEnabled");
    if (enabled != .bool) return error.InvalidStream;
    const arn = try c.str(desc.*, "TableArn");
    if (c.boolean(stream, "StreamEnabled")) {
        const view = c.str(stream, "StreamViewType") catch "NEW_AND_OLD_IMAGES";
        if (!eq(view, "NEW_AND_OLD_IMAGES") and !eq(view, "KEYS_ONLY") and !eq(view, "NEW_IMAGE") and !eq(view, "OLD_IMAGE")) return error.InvalidStream;
        const stamp = try dates.format(a, ms, .iso_millis);
        const label = stamp[0 .. stamp.len - 1];
        try desc.object.put(a, "StreamSpecification", try c.from(a, .{ .StreamEnabled = true, .StreamViewType = view }));
        try desc.object.put(a, "LatestStreamLabel", c.string(label));
        try desc.object.put(a, "LatestStreamArn", c.string(try c.join(a, &.{ arn, "stream", label })));
    } else {
        _ = desc.object.swapRemove("LatestStreamLabel");
        _ = desc.object.swapRemove("LatestStreamArn");
        _ = desc.object.swapRemove("StreamSpecification");
    }
}

pub fn indexDescription(a: A, spec: V, defs: []const V, desc: V, global: bool) !V {
    const label = try c.nameOf(spec, "IndexName");
    const arn = try c.str(desc, "TableArn");
    const on_demand = eq(c.text(c.get(desc, "BillingModeSummary"), "BillingMode"), "PAY_PER_REQUEST");
    const throughput = try c.field(desc, "ProvisionedThroughput");
    _ = try Keys.read(spec, defs);
    var d = try c.from(a, .{ .IndexName = label, .IndexArn = try c.join(a, &.{ arn, "index", label }), .KeySchema = try c.array(spec, "KeySchema"), .Projection = try projection(a, spec) });
    if (global) {
        try d.object.put(a, "IndexStatus", c.string("ACTIVE"));
        if (!on_demand) try d.object.put(a, "ProvisionedThroughput", if (spec.object.get("ProvisionedThroughput")) |v| try capacities(a, v, false) else throughput);
    } else {
        try d.object.put(a, "ItemCount", .{ .integer = 0 });
        try d.object.put(a, "IndexSizeBytes", .{ .integer = 0 });
    }
    return d;
}

pub fn create(db: *Store, a: A, req: V, io: c.Io) !c.Response {
    const name = try tableName(req);
    const table_key = try c.join(a, &.{ "ddb", name });
    if (db.get(table_key) != null) return error.TableInUse;
    const defs = try c.array(req, "AttributeDefinitions");
    try validateDefinitions(a, defs);
    var primary = try Keys.read(req, defs);
    const billing = c.str(req, "BillingMode") catch "PROVISIONED";
    const on_demand = eq(billing, "PAY_PER_REQUEST");
    if (!on_demand and !eq(billing, "PROVISIONED")) return error.InvalidBilling;
    const throughput = try capacities(a, c.get(req, "ProvisionedThroughput"), on_demand);
    const arn = try c.fmt(a, "arn:aws:dynamodb:us-east-1:000000000000:table/{s}", .{name});
    const ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    var desc = try c.from(a, .{
        .TableName = name,
        .TableArn = arn,
        .TableId = try c.uuid(a, io),
        .CreationDateTime = @as(f64, @floatFromInt(ms)) / 1000.0,
        .TableStatus = "ACTIVE",
        .ItemCount = 0,
        .AttributeDefinitions = defs,
        .KeySchema = try c.array(req, "KeySchema"),
        .ProvisionedThroughput = throughput,
    });
    if (on_demand) try desc.object.put(a, "BillingModeSummary", try c.from(a, .{ .BillingMode = billing }));
    try settings(a, &desc, req, ms);
    var indexes = std.StringHashMap(void).init(a);
    for (kinds, 0..) |kind, i| {
        if (!req.object.contains(kind)) continue;
        var list = val.list(a);
        const specs = try c.array(req, kind);
        if (specs.len > 128) return error.InvalidSchema;
        for (specs) |spec| {
            const label = try c.str(spec, "IndexName");
            if ((try indexes.getOrPut(label)).found_existing) return error.InvalidSchema;
            const d = try indexDescription(a, spec, defs, desc, i == 0);
            try list.array.append(d);
        }
        if (list.array.items.len != 0) {
            primary.indexed = true;
            try desc.object.put(a, kind, list);
        }
    }
    if (req.object.contains("Tags")) try @import("ddb_tags.zig").attach(db, a, arn, try c.array(req, "Tags"));
    try db.save(table_key, try c.encode(a, primary));
    try db.saveDocument(try c.join(a, &.{ "schema", name }), try c.encode(a, desc));
    return c.json(a, .{ .TableDescription = desc });
}
