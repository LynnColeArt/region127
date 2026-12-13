// DynamoDB exposes a namespaced wire error code and contextual validation
// messages. Reconstruct attribute names only on the cold error path.
const std = @import("std");
const c = @import("core.zig");
const val = @import("ddb_value.zig");
const Table = @import("ddb_table.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const eq = c.eq;
const bad = "One or more parameter values were invalid: ";

fn keyMessage(db: *c.Store, a: A, op: S, req: V) !S {
    const generic = "The provided key element does not match the schema";
    const table = Table.load(db, a, c.text(req, "TableName")) catch return generic;
    if (eq(op, "Query")) {
        const keys = c.get(req, "KeyConditions");
        if (keys == .null and c.get(req, "KeyConditionExpression") == .null) return "Either the KeyConditions or KeyConditionExpression parameter must be specified in the request.";
        if (keys == .object and !keys.object.contains(table.primary.names[0]) and c.get(req, "IndexName") == .null) {
            return c.fmt(a, "Query condition missed key schema element: {s}", .{table.primary.names[0]});
        }
        if (keys == .object) return "Query key condition not supported";
        return generic;
    }
    const item = c.get(req, if (eq(op, "PutItem")) "Item" else "Key");
    for (table.primary.names, table.primary.types) |key, expected| {
        if (key.len == 0) continue;
        const attr = c.field(item, key) catch return c.fmt(a, bad ++ "Missing the key {s} in the item", .{key});
        const kind = val.kind(attr) catch return generic;
        if (expected != null and kind != expected.?) return generic;
        if (kind == .S and c.text(attr, "S").len == 0) return c.fmt(a, bad ++ "The AttributeValue for a key attribute cannot contain an empty string value. Key: {s}", .{key});
    }
    if (table.primary.indexed) {
        const desc = table.description(db, a) catch return generic;
        const defs = c.array(desc, "AttributeDefinitions") catch return generic;
        for (Table.kinds) |kind| {
            for (c.array(desc, kind) catch continue) |index| {
                const keys = Table.Keys.read(index, defs) catch continue;
                for (keys.names, keys.types) |name, expected| {
                    const got = val.kind(c.get(item, name)) catch continue;
                    if (expected != null and got != expected.?) return c.fmt(a, bad ++ "Type mismatch for Index Key {s} Expected: {s} Actual: {s} Index: {s}", .{ name, @tagName(expected.?), @tagName(got), table.name });
                }
            }
        }
    }
    return generic;
}

fn schemaMessage(a: A, req: V) !S {
    const generic = "Invalid key schema or attribute definition";
    const schema = c.array(req, "KeySchema") catch return generic;
    const defs = c.array(req, "AttributeDefinitions") catch return generic;
    if (defs.len > 256 or schema.len > 2) return generic;
    var missing: std.ArrayList(S) = .empty;
    for (schema) |part| {
        const name = c.str(part, "AttributeName") catch return generic;
        for (defs) |def| {
            if (eq(name, c.text(def, "AttributeName"))) break;
        } else try missing.append(a, name);
    }
    if (missing.items.len == 0) return generic;
    return c.fmt(a, bad ++ "Some index key attributes are not defined in AttributeDefinitions. Keys: [{s}], IndexName: {s}", .{ try std.mem.join(a, ", ", missing.items), c.text(req, "TableName") });
}

pub fn reason(db: *c.Store, a: A, op: S, req: V, err: anyerror) !S {
    switch (err) {
        error.InvalidTable => return "Table name length must be between 3 and 255 characters",
        error.InvalidKey => return keyMessage(db, a, op, req),
        error.InvalidSchema => return schemaMessage(a, req),
        error.InvalidReturnCapacity => return "ReturnConsumedCapacity must be INDEXES | TOTAL | NONE",
        error.InvalidReturnValues => return "ReturnValues must be NONE | ALL_OLD | ALL_NEW | UPDATED_OLD | UPDATED_NEW",
        error.UnsupportedKeyCondition => return "Query key condition not supported",
        error.KeyOperandCount => return bad ++ "Operator used in KeyConditions needs one operand",
        error.BetweenOperandCount => return bad ++ "Operator used in KeyConditions needs two operands",
        error.ConditionTypeMismatch => return bad ++ "Condition parameter type does not match schema type",
        error.OverlappingPaths => return if (eq(op, "UpdateItem"))
            "Invalid UpdateExpression: Two document paths overlap with each other"
        else
            "Invalid ProjectionExpression: Two document paths overlap with each other",
        error.InvalidSelect => {
            const select = c.text(req, "Select");
            if (eq(select, "COUNT")) return bad ++ "Select type COUNT requires that no projection expression be specified";
            if (eq(select, "SPECIFIC_ATTRIBUTES")) return bad ++ "Select type SPECIFIC_ATTRIBUTES requires a projection expression";
            if (eq(select, "ALL_PROJECTED_ATTRIBUTES")) return bad ++ "Select type ALL_PROJECTED_ATTRIBUTES is only supported for Queries with an IndexName";
            return c.fmt(a, "1 validation error detected: Value '{s}' at 'select' failed to satisfy constraint: Member must satisfy enum value set: [ALL_ATTRIBUTES, ALL_PROJECTED_ATTRIBUTES, COUNT, SPECIFIC_ATTRIBUTES]", .{select});
        },
        error.InvalidIndex => return c.fmt(a, "The table does not have the specified index: {s}", .{c.text(req, "IndexName")}),
        error.ConsistentIndex => return "Consistent reads are not supported on global secondary indexes",
        error.InvalidExpression => {
            for ([_][2]S{ .{ "FilterExpression", "QueryFilter" }, .{ "KeyConditionExpression", "KeyConditions" }, .{ "UpdateExpression", "AttributeUpdates" }, .{ "ConditionExpression", "Expected" } }) |pair| {
                if (c.get(req, pair[0]) != .null and c.get(req, pair[1]) != .null) return c.fmt(a, bad ++ "You cannot specify both {s} and {s}", .{ pair[0], pair[1] });
            }
            return "Invalid expression";
        },
        error.EmptyStringSet => return bad ++ "An string set may not be empty",
        error.EmptyNumberSet => return bad ++ "An number set may not be empty",
        error.EmptyBinarySet => return bad ++ "An binary set may not be empty",
        error.DuplicateItem => return if (eq(op, "TransactWriteItems")) "Transaction request cannot include multiple operations on one item" else "Provided list of item keys contains duplicates",
        error.EmptyTransaction => return if (eq(op, "TransactWriteItems")) "TransactItems must contain at least one operation" else "1 validation error detected: Value '[]' at 'transactItems' failed to satisfy constraint: Member must have length greater than or equal to 1",
        error.InvalidLimit => return c.fmt(a, "1 validation error detected: Value '{s}' at 'limit' failed to satisfy constraint: Member must have value greater than 0", .{try c.encode(a, c.get(req, "Limit"))}),
        else => return c.fmt(a, bad ++ "{s}", .{@errorName(err)}),
    }
}
