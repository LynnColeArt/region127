const std = @import("std");
const c = @import("core.zig");
const tags = @import("ddb_tags.zig");
const val = @import("ddb_value.zig");
const paths = @import("ddb_path.zig");
const Table = @import("ddb_table.zig");
const Condition = @import("ddb_condition.zig");
const update = @import("ddb_update.zig");
const query = @import("ddb_query.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const Store = c.Store;
const Response = c.Response;
const eq = c.eq;
const prefix = "com.amazonaws.dynamodb.v20120810#";
const failed_message = "The conditional request failed";

pub fn invalid(a: A, msg: S) !Response {
    return c.fault(a, prefix ++ "ValidationException", msg);
}

const Reference = struct {
    table: Table,
    id: S,
    value: V,
    fn read(db: *Store, a: A, req: V, put: bool) !Reference {
        const table = try Table.load(db, a, try Table.tableName(req));
        const value = try c.field(req, if (put) "Item" else "Key");
        return .{ .table = table, .id = try table.id(a, value, !put), .value = value };
    }
    fn get(self: Reference, db: *Store, a: A, projection: paths.Projection) !V {
        const raw = db.get(self.id) orelse return .null;
        const item = try projection.project(a, try c.parse(a, raw));
        return if (item == .object and item.object.count() != 0) item else .null;
    }
};
fn getItem(db: *Store, a: A, req: V) !Response {
    const ref = try Reference.read(db, a, req, false);
    const p = try paths.Projection.read(a, req);
    if (p.empty()) {
        const raw = db.get(ref.id) orelse return c.empty();
        return .{ .mime = c.json10, .body = try c.fmt(a, "{{\"Item\":{s}}}", .{raw}) };
    }
    const item = try ref.get(db, a, p);
    return if (item == .null) c.empty() else c.json(a, .{ .Item = item });
}

const Write = enum { Put, Update, Delete, ConditionCheck };
const Result = struct { failed: bool = false, attrs: V = .null };

fn write(db: *Store, a: A, ref: Reference, op: Write, req: V) !Result {
    const rv = c.str(req, "ReturnValues") catch "NONE";
    if (!eq(rv, "NONE") and !eq(rv, "ALL_OLD") and !eq(rv, "ALL_NEW") and !eq(rv, "UPDATED_NEW") and !eq(rv, "UPDATED_OLD")) return error.InvalidReturnValues;
    const failure = c.str(req, "ReturnValuesOnConditionCheckFailure") catch "NONE";
    if (!eq(failure, "ALL_OLD") and !eq(failure, "NONE")) return error.InvalidReturnValues;
    const cond = try Condition.read(a, req, "ConditionExpression", "Expected");
    if (op == .ConditionCheck and cond.program.items.len == 0) return error.InvalidExpression;
    const needs_old = op == .Update or cond.program.items.len != 0 or eq(rv, "ALL_OLD");
    const old = if (!needs_old) V.null else if (db.get(ref.id)) |raw| try c.parse(a, raw) else V.null;
    if (!try cond.matches(a, old)) return .{ .failed = true, .attrs = if (eq(failure, "ALL_OLD")) old else .null };
    var attrs = if (eq(rv, "ALL_OLD")) old else V.null;
    switch (op) {
        .ConditionCheck => {},
        .Delete => try db.remove(ref.id),
        .Put => {
            try val.validateItem(a, ref.value);
            try ref.table.checkIndexes(db, a, ref.value);
            try db.saveDocument(ref.id, try c.encode(a, ref.value));
        },
        .Update => {
            const result = try update.apply(a, req, ref.table.primary.names, if (old == .null) ref.value else old);
            try ref.table.checkIndexes(db, a, result.item);
            try db.saveDocument(ref.id, try c.encode(a, result.item));
            if (eq(rv, "ALL_NEW")) attrs = result.item;
            if (!result.changed.empty() and (eq(rv, "UPDATED_OLD") or eq(rv, "UPDATED_NEW"))) {
                attrs = try result.changed.project(a, if (eq(rv, "UPDATED_OLD")) old else result.item);
            }
        },
    }
    return .{ .attrs = attrs };
}
fn writeItem(db: *Store, a: A, op: Write, req: V) !Response {
    const ref = try Reference.read(db, a, req, op == .Put);
    const result = try write(db, a, ref, op, req);
    if (result.failed) {
        var res = try c.toJson(a, .{ .__type = prefix ++ "ConditionalCheckFailedException", .message = failed_message, .Item = if (result.attrs != .null) result.attrs else @as(?V, null) });
        res.status = .bad_request;
        return res;
    }
    if (result.attrs == .object and result.attrs.object.count() != 0) return c.json(a, .{ .Attributes = result.attrs });
    return c.empty();
}

fn batch(db: *Store, a: A, req: V, read: bool) !Response {
    const requests = try c.field(req, "RequestItems");
    if (requests != .object or requests.object.count() == 0) return error.InvalidBatch;
    const max: usize = if (read) 100 else 25;
    var seen = std.StringHashMap(void).init(a);
    var responses = c.object();
    var pending = c.object();
    var total: usize = 0;
    var it = requests.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (name.len < 3 or name.len > 255 or std.mem.findScalar(u8, name, '/') != null) return error.InvalidTable;
        const table = try Table.load(db, a, name);
        const spec = entry.value_ptr.*;
        const items = if (read) try c.array(spec, "Keys") else if (spec == .array) spec.array.items else return error.InvalidBatch;
        if (items.len == 0 or items.len > max - seen.count()) return error.InvalidBatch;
        const projection = if (read) try paths.Projection.read(a, spec) else paths.Projection{};
        var found = val.list(a);
        var rest = val.list(a);
        for (items) |item| {
            if (read) {
                const id = try table.id(a, item, true);
                if ((try seen.getOrPut(id)).found_existing) return error.DuplicateItem;
                const raw = db.get(id) orelse continue;
                if (total + raw.len > 16 * 1024 * 1024) {
                    try rest.array.append(item);
                    continue;
                }
                total += raw.len;
                try found.array.append(try projection.project(a, try c.parse(a, raw)));
            } else {
                if (item != .object or item.object.count() != 1) return error.InvalidBatch;
                const action = item.object.keys()[0];
                const put = eq(action, "PutRequest");
                if (!put and !eq(action, "DeleteRequest")) return error.InvalidBatch;
                const data = item.object.values()[0];
                if (data != .object or data.object.count() != 1) return error.InvalidBatch;
                const value = try c.field(data, if (put) "Item" else "Key");
                const id = try table.id(a, value, !put);
                if ((try seen.getOrPut(id)).found_existing) return error.DuplicateItem;
                _ = try write(db, a, .{ .table = table, .id = id, .value = value }, if (put) .Put else .Delete, data);
            }
        }
        if (read) {
            try responses.object.put(a, name, found);
            if (rest.array.items.len > 0) {
                var retry = spec;
                try retry.object.put(a, "Keys", rest);
                try pending.object.put(a, name, retry);
            }
        }
    }
    return if (read) c.json(a, .{ .Responses = responses, .UnprocessedKeys = pending }) else c.json(a, .{ .UnprocessedItems = pending });
}

fn transactGet(db: *Store, a: A, req: V, sdk: bool) !Response {
    const items = c.array(req, "TransactItems") catch return error.EmptyTransaction;
    if (items.len == 0) return error.EmptyTransaction;
    if (items.len > 100) return error.InvalidTransaction;
    var seen = std.StringHashMap(void).init(a);
    var responses = val.list(a);
    for (items) |wrapper| {
        if (wrapper != .object or wrapper.object.count() != 1) return error.InvalidTransaction;
        const spec = try c.field(wrapper, "Get");
        const ref = try Reference.read(db, a, spec, false);
        if ((try seen.getOrPut(ref.id)).found_existing) return error.DuplicateItem;
        const item = try ref.get(db, a, try paths.Projection.read(a, spec));
        var result = c.object();
        // The mounted Go handler wraps a GetItem response in a second Item.
        if (item != .null) try result.object.put(a, "Item", if (sdk) item else try c.from(a, .{ .Item = item }));
        try responses.array.append(result);
    }
    if (sdk) return c.json(a, .{ .Responses = responses });
    return c.json(a, .{ .Responses = responses, .UnprocessedKeys = val.list(a) });
}

// The request journal rolls back the complete batch on a failure response.
// Resolve and deduplicate the primary keys first. Each condition can then
// see the corresponding pre-transaction item even after unrelated writes.
fn transactWrite(db: *Store, a: A, req: V) !Response {
    const items = c.array(req, "TransactItems") catch return error.EmptyTransaction;
    if (items.len == 0) return error.EmptyTransaction;
    if (items.len > 25) return error.InvalidTransaction;
    const Action = struct { op: Write, ref: Reference, request: V };
    const actions = try a.alloc(Action, items.len);
    var seen = std.StringHashMap(void).init(a);
    for (items, actions) |wrapper, *action| {
        if (wrapper != .object or wrapper.object.count() != 1) return error.InvalidTransaction;
        const op = std.meta.stringToEnum(Write, wrapper.object.keys()[0]) orelse return error.InvalidTransaction;
        const spec = wrapper.object.values()[0];
        const ref = try Reference.read(db, a, spec, op == .Put);
        if ((try seen.getOrPut(ref.id)).found_existing) return error.DuplicateItem;
        action.* = .{ .op = op, .ref = ref, .request = spec };
    }
    var reasons = val.list(a);
    var failed = false;
    for (actions) |action| {
        const result = write(db, a, action.ref, action.op, action.request) catch |err| switch (err) {
            error.OutOfMemory, error.StoreFull => return err,
            else => {
                failed = true;
                try reasons.array.append(try c.from(a, .{ .Code = "ValidationError", .Message = @errorName(err) }));
                continue;
            },
        };
        if (result.failed) {
            failed = true;
            var reason = try c.from(a, .{ .Code = "ConditionalCheckFailed", .Message = failed_message });
            if (result.attrs != .null) try reason.object.put(a, "Item", result.attrs);
            try reasons.array.append(reason);
        } else try reasons.array.append(try c.from(a, .{ .Code = "None", .Message = null }));
    }
    if (!failed) return c.empty();
    var response = try c.json(a, .{ .__type = prefix ++ "TransactionCanceledException", .message = "Transaction cancelled, please request cancellation for this transaction", .CancellationReasons = reasons });
    response.status = .bad_request;
    return response;
}

fn listTables(db: *Store, a: A, req: V) !Response {
    const keys = try db.keys(a, "ddb/");
    const limit = try c.optionalNumber(req, "Limit", 100, 100);
    const marker = c.text(req, "ExclusiveStartTableName");
    var names: std.ArrayList(S) = .empty;
    var last: ?S = null;
    for (keys) |key| {
        const name = key[4..];
        if (!std.mem.lessThan(u8, marker, name)) continue;
        if (names.items.len == limit) {
            last = names.items[limit - 1];
            break;
        }
        try names.append(a, name);
    }
    return c.toJson(a, .{ .TableNames = names.items, .LastEvaluatedTableName = last });
}
fn tableOp(db: *Store, a: A, req: V, remove: bool) !Response {
    const table = try Table.load(db, a, try Table.tableName(req));
    var desc = try table.description(db, a);
    if (desc != .object) return error.InvalidSchema;
    const items = try db.keys(a, try c.join(a, &.{ "item", table.name, "" }));
    try desc.object.put(a, "ItemCount", .{ .integer = @intCast(items.len) });
    if (!remove) return c.json(a, .{ .Table = desc });
    if (c.boolean(desc, "DeletionProtectionEnabled")) return error.DeletionProtectionEnabled;
    try tags.drop(db, a, table.name, null);
    for (items) |item| try db.remove(item);
    try db.remove(try c.join(a, &.{ "schema", table.name }));
    try db.remove(try c.join(a, &.{ "ddb", table.name }));
    try desc.object.put(a, "TableStatus", c.string("DELETING"));
    return c.json(a, .{ .TableDescription = desc });
}

fn execute(db: *Store, a: A, payload: V) !Response {
    const statement = @import("ddb_statement.zig");
    const plan = try statement.compile(db, a, payload);
    const req = plan.request;
    if (plan.op == .select) {
        if (plan.order) |field| {
            const index = try query.Index.resolve(db, a, plan.table, req);
            const filter = try Condition.read(a, req, "FilterExpression", "ScanFilter");
            if (eq(field, index.keys.names[1])) {
                // Sorting by range is defined within one hash partition.
                _ = try filter.exactKey(a, .{ index.keys.names[0], "" });
            } else if (!eq(field, index.keys.names[0])) return error.InvalidOrder;
        }
        const response = try query.run(db, a, plan.table, req, true);
        const page = try c.parse(a, response.body);
        const key = c.get(page, "LastEvaluatedKey");
        const token = if (key != .null) try c.base64(a, try c.encode(a, .{ .statement = plan.fingerprint, .key = key })) else null;
        return c.toJson(a, .{ .Items = page.object.get("Items") orelse val.list(a), .NextToken = token, .LastEvaluatedKey = if (key != .null) key else @as(?V, null) });
    }
    const op: Write = switch (plan.op) {
        .insert => .Put,
        .update => .Update,
        .delete => .Delete,
        .select => unreachable,
    };
    const response = try writeItem(db, a, op, req);
    if (response.status != .ok) {
        if (op != .Put) return response;
        var err = try c.parse(a, response.body);
        if (err != .object) return error.InvalidStatement;
        try err.object.put(a, "__type", c.string(prefix ++ "DuplicateItemException"));
        try err.object.put(a, "message", c.string("An item with the same key already exists"));
        return .{ .status = response.status, .body = try c.encode(a, err), .mime = response.mime };
    }
    if (eq(plan.returning, "NONE")) return c.empty();
    const result = try c.parse(a, response.body);
    const attrs = c.get(result, "Attributes");
    var items = val.list(a);
    if (attrs != .null) try items.array.append(attrs);
    return c.json(a, .{ .Items = items });
}

const Operation = enum {
    ExecuteStatement,
    CreateTable,
    UpdateTable,
    ListTables,
    DescribeTable,
    DeleteTable,
    TagResource,
    UntagResource,
    ListTagsOfResource,
    BatchGetItem,
    BatchWriteItem,
    GetItem,
    PutItem,
    UpdateItem,
    DeleteItem,
    TransactGetItems,
    TransactWriteItems,
    Query,
    Scan,
};

fn dispatch(db: *Store, a: A, op: Operation, req: V, io: c.Io, sdk: bool) !Response {
    const capacity = c.text(req, "ReturnConsumedCapacity");
    if (capacity.len != 0 and !eq(capacity, "INDEXES") and !eq(capacity, "TOTAL") and !eq(capacity, "NONE")) return error.InvalidReturnCapacity;
    return switch (op) {
        .ExecuteStatement => execute(db, a, req),
        .CreateTable => Table.create(db, a, req, io),
        .UpdateTable => @import("ddb_admin.zig").update(db, a, req, io),
        .ListTables => listTables(db, a, req),
        .DescribeTable, .DeleteTable => tableOp(db, a, req, op == .DeleteTable),
        .TagResource, .UntagResource, .ListTagsOfResource => tags.handle(db, a, @tagName(op), req),
        .BatchGetItem, .BatchWriteItem => batch(db, a, req, op == .BatchGetItem),
        .GetItem => getItem(db, a, req),
        .PutItem => writeItem(db, a, .Put, req),
        .UpdateItem => writeItem(db, a, .Update, req),
        .DeleteItem => writeItem(db, a, .Delete, req),
        .TransactGetItems => transactGet(db, a, req, sdk),
        .TransactWriteItems => transactWrite(db, a, req),
        .Query, .Scan => query.run(db, a, try Table.load(db, a, try Table.tableName(req)), req, op == .Scan),
    };
}
pub fn handle(db: *Store, a: A, op: S, body: S, io: c.Io, sdk: bool) !Response {
    const action = std.meta.stringToEnum(Operation, op) orelse {
        var res = try c.json(a, .{ .__type = "UnknownOperationException" });
        res.status = .bad_request;
        if (!sdk) try res.add(a, "x-amzn-RequestId", try c.uuid(a, io));
        return res;
    };
    const req = try c.requestObject(a, body);
    return dispatch(db, a, action, req, io, sdk) catch |err| switch (err) {
        error.OutOfMemory, error.StoreFull => return err,
        error.InvalidArn => c.fault(a, prefix ++ "InvalidArn", "Invalid resource ARN"),
        error.MissingTable => c.fault(a, prefix ++ "ResourceNotFoundException", if (c.str(req, "TableName")) |name|
            try c.fmt(a, "Requested resource not found: Table: {s} not found", .{name})
        else |_|
            "Requested resource not found"),
        error.TableInUse => c.fault(a, prefix ++ "ResourceInUseException", try c.fmt(a, "Table already exists: {s}", .{c.text(req, "TableName")})),
        else => invalid(a, try @import("ddb_errors.zig").reason(db, a, op, req, err)),
    };
}
