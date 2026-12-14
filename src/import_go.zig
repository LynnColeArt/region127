//! One-way offline conversion of Flocigo's version-1 snapshots. Neither
//! source file is ever opened for writing. No output becomes visible until
//! all services pass their normal schema and item checks.
const std = @import("std");
const c = @import("core.zig");
const table = @import("ddb_table.zig");
const val = @import("ddb_value.zig");
const events = @import("events.zig");
const S = c.S;
const A = c.A;
const V = c.V;
const Io = c.Io;
const Store = c.Store;

const Stats = struct { tables: usize = 0, items: usize = 0, buses: usize = 0, rules: usize = 0 };

fn requireMap(value: V) !V {
    if (value != .object) return error.InvalidSnapshot;
    return value;
}

fn optionalMap(value: V) !V {
    return if (value == .null) c.object() else requireMap(value);
}

fn checkName(expected: S, record: V, field: S) !void {
    if (!c.eq(expected, try c.str(record, field))) return error.NameMismatch;
}

fn keySchema(a: A, record: V) !V {
    var schema = val.list(a);
    try schema.array.append(try c.from(a, .{ .AttributeName = try c.str(record, "PK"), .KeyType = "HASH" }));
    const sk = try c.field(record, "SK");
    if (sk != .string) return error.InvalidSnapshot;
    if (sk.string.len != 0) {
        try schema.array.append(try c.from(a, .{ .AttributeName = sk.string, .KeyType = "RANGE" }));
    }
    return schema;
}

fn indexes(a: A, record: V, name: S) !V {
    const map = try optionalMap(try c.field(record, name));
    var specs = val.list(a);
    var it = map.object.iterator();
    while (it.next()) |kv| {
        const idx = kv.value_ptr.*;
        try checkName(kv.key_ptr.*, idx, "Name");
        const proj = c.str(idx, "ProjType") catch "ALL";
        var projection = try c.from(a, .{ .ProjectionType = proj });
        if (c.eq(proj, "INCLUDE")) {
            try projection.object.put(a, "NonKeyAttributes", try c.field(idx, "ProjAttrs"));
        }
        try specs.array.append(try c.from(a, .{ .IndexName = kv.key_ptr.*, .KeySchema = try keySchema(a, idx), .Projection = projection }));
    }
    return specs;
}

fn loadTable(db: *Store, io: Io, a: A, name: S, rec: V, stats: *Stats) !void {
    try checkName(name, rec, "Name");
    const defs = try requireMap(try c.field(rec, "AttrDefs"));
    var attributes = val.list(a);
    var it = defs.object.iterator();
    while (it.next()) |kv| {
        try attributes.array.append(try c.from(a, .{ .AttributeName = kv.key_ptr.*, .AttributeType = kv.value_ptr.* }));
    }
    var req = try c.from(a, .{
        .TableName = name,
        .AttributeDefinitions = attributes,
        .KeySchema = try keySchema(a, rec),
        .BillingMode = c.str(rec, "BillingMode") catch "PROVISIONED",
        .ProvisionedThroughput = .{ .ReadCapacityUnits = try c.field(rec, "RCU"), .WriteCapacityUnits = try c.field(rec, "WCU") },
        .GlobalSecondaryIndexes = try indexes(a, rec, "GSIs"),
        .LocalSecondaryIndexes = try indexes(a, rec, "LSIs"),
    });
    const enabled = try c.field(rec, "StreamEnabled");
    if (enabled != .bool) return error.InvalidSnapshot;
    if (enabled.bool) {
        try req.object.put(a, "StreamSpecification", try c.from(a, .{ .StreamEnabled = true, .StreamViewType = try c.str(rec, "StreamViewType") }));
    }
    _ = try table.create(db, a, req, io);
    const t = try table.load(db, a, name);
    var desc = try t.description(db, a);
    const created = try c.field(rec, "Created");
    const seconds = try c.asFloat(created);
    if (seconds < 0 or seconds > 253402300799) return error.InvalidTime;
    try desc.object.put(a, "CreationDateTime", created);
    try desc.object.put(a, "TableId", c.string(try c.str(rec, "TableID")));
    try table.settings(a, &desc, req, @intFromFloat(seconds * 1000));
    const items = try optionalMap(try c.field(rec, "Items"));
    try desc.object.put(a, "ItemCount", .{ .integer = @intCast(items.object.count()) });
    try db.saveDocument(try c.join(a, &.{ "schema", name }), try c.encode(a, desc));
    stats.tables += 1;

    // Go's composite map keys are implementation-specific. Rebuild them
    // from the typed attributes and reject unexpected duplicate keys.
    var scratch = std.heap.ArenaAllocator.init(c.heap);
    defer scratch.deinit();
    const temp = scratch.allocator();
    for (items.object.values()) |item| {
        defer _ = scratch.reset(.{ .retain_with_limit = 65536 });
        try val.validateItem(temp, item);
        try table.validateIndexKeys(temp, desc, item);
        const id = try t.id(temp, item, false);
        if (db.get(id) != null) return error.DuplicateKey;
        try db.saveDocument(id, try c.encode(temp, item));
        stats.items += 1;
    }
}

fn loadBus(db: *Store, io: Io, a: A, name: S, rec: V, stats: *Stats) !void {
    try checkName(name, rec, "name");
    if ((try events.create(db, a, io, name)).status != .ok) return error.InvalidEventBus;
    const key = try c.join(a, &.{ "bus", name });
    var info = try c.parse(a, db.get(key) orelse return error.InvalidEventBus);
    try checkName(try c.str(info, "Arn"), rec, "arn");
    for ([_]S{ "created", "modified" }, [_]S{ "CreationTime", "LastModifiedTime" }) |src, dst| {
        if (rec.object.get(src)) |timestamp| {
            if (timestamp != .integer or timestamp.integer < 0) return error.InvalidTime;
            try info.object.put(a, dst, timestamp);
        }
    }
    try db.saveDocument(key, try c.encode(a, info));
    stats.buses += 1;
    const rules = try optionalMap(c.get(rec, "rules"));
    var it = rules.object.iterator();
    while (it.next()) |kv| {
        const rule = kv.value_ptr.*;
        try checkName(kv.key_ptr.*, rule, "name");
        const owner = c.text(rule, "eventBusName");
        if (owner.len != 0 and !c.eq(owner, name)) return error.NameMismatch;
        var v = try c.from(a, .{ .Name = kv.key_ptr.*, .EventBusName = name, .State = try c.str(rule, "state") });
        for ([_]S{ "eventPattern", "scheduleExpression", "description", "roleArn", "managedBy" }) |field| {
            if (rule.object.get(field)) |value| {
                if (value != .string) return error.InvalidRule;
                const attr = try a.dupe(u8, field);
                attr[0] = std.ascii.toUpper(attr[0]);
                try v.object.put(a, attr, value);
            }
        }
        const res = try events.handle(db, a, "PutRule", v, io, .{ .method = .POST, .path = "eventbridge/", .query = "" });
        if (res.status != .ok) return error.InvalidRule;
        try checkName(try c.str(try c.parse(a, res.body), "RuleArn"), rule, "arn");
        stats.rules += 1;
    }
}

fn load(db: *Store, io: Io, dir: S, stats: *Stats, comptime dynamo: bool) !bool {
    var arena = std.heap.ArenaAllocator.init(c.heap);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try c.join(a, &.{ dir, if (dynamo) "ddb" else "eventbridge", "store.json" });
    const raw = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(128 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    const snapshot = try c.parse(a, raw);
    const version = try c.field(snapshot, if (dynamo) "Version" else "version");
    if (version != .integer or version.integer != 1) return error.UnsupportedSnapshotVersion;
    const records = try requireMap(try c.field(snapshot, if (dynamo) "Tables" else "buses"));
    var scratch = std.heap.ArenaAllocator.init(c.heap);
    defer scratch.deinit();
    var it = records.object.iterator();
    while (it.next()) |kv| {
        defer _ = scratch.reset(.{ .retain_with_limit = 65536 });
        const convert = if (dynamo) loadTable else loadBus;
        try convert(db, io, scratch.allocator(), kv.key_ptr.*, kv.value_ptr.*, stats);
    }
    return true;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const help = args.len == 2 and (c.eq(args[1], "--help") or c.eq(args[1], "-h") or c.eq(args[1], "-help"));
    if (args.len != 3 or args[1].len == 0 or args[2].len == 0) {
        std.debug.print("Usage: region127-import-go GO_DATA_DIR NEW_ZIG_DATA_DIR\n", .{});
        if (help) return;
        return error.InvalidArguments;
    }
    var db = Store{};
    defer db.deinit();
    var stats = Stats{};
    const tables = try load(&db, io, args[1], &stats, true);
    const buses = try load(&db, io, args[1], &stats, false);
    if (!tables and !buses) return error.NoFlocigoSnapshots;
    if (db.get("bus/default") == null) _ = try events.create(&db, a, io, "default");
    try Io.Dir.cwd().createDirPath(io, args[2]);
    const destination = try Store.snapshotPath(a, io, args[2]);
    try db.publishNew(io, destination);
    std.debug.print("Imported {d} tables, {d} items, {d} buses and {d} rules into {s}\n", .{ stats.tables, stats.items, stats.buses, stats.rules, destination });
}
