// Update metadata in an isolated copy. Publish the new descriptor only
// after every existing item has passed the new secondary key constraints.
const std = @import("std");
const c = @import("core.zig");
const Table = @import("ddb_table.zig");
const val = @import("ddb_value.zig");
const A = c.A;
const V = c.V;
const S = c.S;
const eq = c.eq;

fn mergeDefinitions(a: A, desc: *V, additions: []const V) !void {
    try Table.validateDefinitions(a, additions);
    var defs = try c.field(desc.*, "AttributeDefinitions");
    if (defs != .array) return error.InvalidSchema;
    for (additions) |def| {
        const name = try c.str(def, "AttributeName");
        for (defs.array.items) |old| {
            if (!eq(name, c.text(old, "AttributeName"))) continue;
            if (!eq(c.text(def, "AttributeType"), c.text(old, "AttributeType"))) return error.InvalidSchema;
            break;
        } else try defs.array.append(def);
    }
    if (defs.array.items.len > 256) return error.InvalidSchema;
    try desc.object.put(a, "AttributeDefinitions", defs);
}

fn changeCapacity(a: A, desc: *V, req: V) !bool {
    const prior = c.text(c.get(desc.*, "BillingModeSummary"), "BillingMode");
    var demand = eq(prior, "PAY_PER_REQUEST");
    if (req.object.contains("BillingMode")) {
        const mode = try c.str(req, "BillingMode");
        demand = eq(mode, "PAY_PER_REQUEST");
        if (!demand and !eq(mode, "PROVISIONED")) return error.InvalidBilling;
        try desc.object.put(a, "BillingModeSummary", try c.from(a, .{ .BillingMode = mode }));
    }
    if (req.object.contains("ProvisionedThroughput") or demand != eq(prior, "PAY_PER_REQUEST")) {
        const throughput = try Table.capacities(a, c.get(req, "ProvisionedThroughput"), demand);
        try desc.object.put(a, "ProvisionedThroughput", throughput);
    }
    return demand;
}

fn changeIndexes(db: *c.Store, a: A, desc: *V, req: V, demand: bool) !void {
    const global = Table.kinds[0];
    var indexes = desc.object.get(global) orelse val.list(a);
    if (indexes != .array) return error.InvalidSchema;
    if (req.object.contains("GlobalSecondaryIndexUpdates")) {
        const updates = try c.array(req, "GlobalSecondaryIndexUpdates");
        if (updates.len == 0 or updates.len > 128) return error.InvalidSchema;
        var seen = std.StringHashMap(void).init(a);
        for (updates) |action| {
            if (action != .object or action.object.count() != 1) return error.InvalidSchema;
            const op = action.object.keys()[0];
            const spec = action.object.values()[0];
            const name = try c.nameOf(spec, "IndexName");
            if ((try seen.getOrPut(name)).found_existing) return error.InvalidSchema;
            const pos: ?usize = for (indexes.array.items, 0..) |index, i| {
                if (eq(name, c.text(index, "IndexName"))) break i;
            } else null;
            if (eq(op, "Create")) {
                if (pos != null or indexes.array.items.len >= 128) return error.InvalidSchema;
                for (c.array(desc.*, Table.kinds[1]) catch &.{}) |local| {
                    if (eq(name, c.text(local, "IndexName"))) return error.InvalidSchema;
                }
                const defs = try c.array(desc.*, "AttributeDefinitions");
                try indexes.array.append(try Table.indexDescription(a, spec, defs, desc.*, true));
            } else if (eq(op, "Delete")) {
                _ = indexes.array.orderedRemove(pos orelse return error.InvalidIndex);
                try @import("ddb_tags.zig").drop(db, a, try c.str(desc.*, "TableName"), name);
            } else if (eq(op, "Update")) {
                const idx = &indexes.array.items[pos orelse return error.InvalidIndex];
                if (idx.* != .object or demand) return error.InvalidCapacity;
                const capacity = try Table.capacities(a, try c.field(spec, "ProvisionedThroughput"), false);
                try idx.object.put(a, "ProvisionedThroughput", capacity);
            } else return error.InvalidSchema;
        }
    }
    for (indexes.array.items) |*index| {
        if (index.* != .object) return error.InvalidSchema;
        if (demand) {
            _ = index.object.swapRemove("ProvisionedThroughput");
        } else if (!index.object.contains("ProvisionedThroughput")) {
            try index.object.put(a, "ProvisionedThroughput", try c.field(desc.*, "ProvisionedThroughput"));
        }
    }
    if (indexes.array.items.len == 0) {
        _ = desc.object.swapRemove(global);
    } else try desc.object.put(a, global, indexes);
}

pub fn update(db: *c.Store, a: A, req: V, io: c.Io) !c.Response {
    const name = try Table.tableName(req);
    const table = try Table.load(db, a, name);
    var desc = try table.description(db, a);
    if (desc != .object or req.object.count() < 2) return error.InvalidSchema;
    for (req.object.keys()) |field| {
        for ([_]S{ "TableName", "AttributeDefinitions", "GlobalSecondaryIndexUpdates", "ProvisionedThroughput", "BillingMode", "StreamSpecification", "DeletionProtectionEnabled" }) |allowed| {
            if (eq(field, allowed)) break;
        } else return error.InvalidSchema;
    }
    if (req.object.contains("AttributeDefinitions")) {
        if (!req.object.contains("GlobalSecondaryIndexUpdates")) return error.InvalidSchema;
        try mergeDefinitions(a, &desc, try c.array(req, "AttributeDefinitions"));
    }
    const demand = try changeCapacity(a, &desc, req);
    try Table.settings(a, &desc, req, c.Io.Timestamp.now(io, .real).toMilliseconds());
    try changeIndexes(db, a, &desc, req, demand);
    var primary = table.primary;
    primary.indexed = desc.object.contains(Table.kinds[0]) or desc.object.contains(Table.kinds[1]);
    const items = try db.keys(a, try c.join(a, &.{ "item", name, "" }));
    if (primary.indexed and req.object.contains("GlobalSecondaryIndexUpdates")) {
        var scratch = std.heap.ArenaAllocator.init(c.heap);
        defer scratch.deinit();
        const temp = scratch.allocator();
        for (items) |key| {
            defer _ = scratch.reset(.{ .retain_with_limit = 65536 });
            try Table.validateIndexKeys(temp, desc, try c.parse(temp, db.get(key) orelse return error.InvalidKey));
        }
    }
    try desc.object.put(a, "ItemCount", .{ .integer = @intCast(items.len) });
    try db.save(try c.join(a, &.{ "ddb", name }), try c.encode(a, primary));
    try db.saveDocument(try c.join(a, &.{ "schema", name }), try c.encode(a, desc));
    return c.json(a, .{ .TableDescription = desc });
}
