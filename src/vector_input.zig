//! Field types are checked before looking up an index, as in Flocigo's
//! JSON decoder. Semantic validation and mutations stay in vectors.zig.
const std = @import("std");
const c = @import("core.zig");
const V = c.V;
const S = c.S;
const A = c.A;
const eq = c.eq;

pub const Operation = enum {
    CreateVectorBucket,
    GetVectorBucket,
    DeleteVectorBucket,
    ListVectorBuckets,
    CreateVectorIndex,
    GetVectorIndex,
    DeleteVectorIndex,
    ListVectorIndexes,
    PutVectors,
    GetVectors,
    DeleteVectors,
    ListVectors,
    SearchVectors,
    pub fn of(name: S) ?Operation {
        inline for (std.meta.fields(Operation)) |field| {
            if (std.ascii.eqlIgnoreCase(name, field.name)) return @enumFromInt(field.value);
        }
        if (std.ascii.eqlIgnoreCase(name, "QueryVectors")) return .SearchVectors;
        if (eq(name, "CreateIndex")) return .CreateVectorIndex;
        if (eq(name, "GetIndex")) return .GetVectorIndex;
        if (eq(name, "DeleteIndex")) return .DeleteVectorIndex;
        if (eq(name, "ListIndexes")) return .ListVectorIndexes;
        return null;
    }
};

const prefix = "The request body is not valid JSON: ";
const bad_data = prefix ++ "ValidationException: Vector data must be an object with a float32 array.";

fn mismatch(a: A, op: S, key: S, value: V, expected: S) !S {
    const actual: S = switch (value) {
        .array => "array",
        .object => "object",
        .bool => "bool",
        .string => "string",
        .null => "null",
        else => if (eq(expected, "int")) try c.fmt(a, "number {s}", .{try c.encode(a, value)}) else "number",
    };
    return c.fmt(a, prefix ++ "json: cannot unmarshal {s} into Go struct field {s}Input.{s} of type {s}", .{ actual, op, key, expected });
}

fn dataValid(data: V) bool {
    if (data == .null) return true;
    const coords = if (data == .array) data.array.items else c.array(data, "float32") catch return false;
    for (coords) |coord| {
        const x = c.asFloat(coord) catch return false;
        if (@abs(x) > std.math.floatMax(f32)) return false;
    }
    return true;
}

fn strings(a: A, op: S, key: S, value: V) !?S {
    if (value == .null) return null;
    if (value != .array) return try mismatch(a, op, key, value, "[]string");
    for (value.array.items) |item| {
        if (item != .string) return try mismatch(a, op, key, item, "string");
    }
    return null;
}

pub fn issue(a: A, op: Operation, v: V) !?S {
    const name = @tagName(op);
    const bucket_only = switch (op) {
        .CreateVectorBucket, .GetVectorBucket, .DeleteVectorBucket, .ListVectorBuckets, .ListVectorIndexes => true,
        else => false,
    };
    const listing = op == .ListVectorBuckets or op == .ListVectorIndexes or op == .ListVectors;
    var it = v.object.iterator();
    while (it.next()) |field| {
        const key = field.key_ptr.*;
        const value = field.value_ptr.*;
        if (value == .null) continue;
        if ((op != .ListVectorBuckets and eq(key, "vectorBucketName")) or
            (!bucket_only and eq(key, "indexName")) or (listing and eq(key, "nextToken")) or
            (op == .ListVectorBuckets and eq(key, "prefix")) or
            (op == .CreateVectorIndex and (eq(key, "dataType") or eq(key, "distanceMetric"))))
        {
            if (value != .string) return try mismatch(a, name, key, value, "string");
        } else if ((listing and eq(key, "maxResults")) or
            (op == .ListVectors and (eq(key, "segmentIndex") or eq(key, "segmentCount"))) or
            (op == .CreateVectorIndex and eq(key, "dimension")) or
            (op == .SearchVectors and eq(key, "topK")))
        {
            if (value != .integer) return try mismatch(a, name, key, value, "int");
        } else if (((op == .GetVectors or op == .ListVectors) and (eq(key, "returnData") or eq(key, "returnMetadata"))) or
            (op == .SearchVectors and (eq(key, "returnDistance") or eq(key, "returnMetadata"))))
        {
            if (value != .bool) return try mismatch(a, name, key, value, "bool");
        } else if ((op == .CreateVectorIndex and eq(key, "nonfilterableMetadataKeys")) or
            ((op == .GetVectors or op == .DeleteVectors) and eq(key, "keys")))
        {
            if (try strings(a, name, key, value)) |reason| return reason;
        } else if (op == .SearchVectors and eq(key, "queryVector")) {
            if (!dataValid(value)) return bad_data;
        } else if (op == .PutVectors and eq(key, "vectors")) {
            if (value != .array) return try mismatch(a, name, key, value, "[]s3vectors.PutVectorInput");
            for (value.array.items) |item| {
                if (item == .null) continue;
                if (item != .object) return try mismatch(a, name, key, item, "s3vectors.PutVectorInput");
                if (!dataValid(c.get(item, "data"))) return bad_data;
                const id = c.get(item, "key");
                if (id != .null and id != .string) return try mismatch(a, "PutVector", "vectors.key", id, "string");
                const meta = c.get(item, "metadata");
                if (meta != .null and meta != .object) return try mismatch(a, "PutVector", "vectors.metadata", meta, "map[string]interface {}");
            }
        } else if (op == .CreateVectorBucket and eq(key, "tags")) {
            if (value != .object) return try mismatch(a, name, key, value, "map[string]string");
            for (value.object.values()) |tag| if (tag != .string and tag != .null) return try mismatch(a, name, key, tag, "string");
        } else if (op == .CreateVectorBucket and eq(key, "encryptionConfiguration")) {
            if (value != .object) return try mismatch(a, name, key, value, "s3vectors.EncryptionConfiguration");
            for ([_]S{ "sseAlgorithm", "kmsKeyArn" }) |sub| {
                const option = c.get(value, sub);
                if (option == .null or option == .string) continue;
                const actual: S = switch (option) {
                    .array => "array",
                    .object => "object",
                    .bool => "bool",
                    else => "number",
                };
                return try c.fmt(a, prefix ++ "json: cannot unmarshal {s} into Go struct field EncryptionConfiguration.encryptionConfiguration.{s} of type string", .{ actual, sub });
            }
        }
    }
    return null;
}
