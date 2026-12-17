const std = @import("std");
const c = @import("core.zig");
const signing = @import("signing.zig");
const Io = c.Io;
const A = c.A;
const S = c.S;
const Response = c.Response;
const Store = c.Store;
const eq = c.eq;
const starts = c.starts;
const failure = c.failure;
const jerr = c.jerr;

const Request = c.Request;

const Service = enum {
    s3,
    lambda,
    sqs,
    ddb,
    eventbridge,
    kinesis,
    sfn,
    s3vectors,
    logs,
    metrics,
    fn fromRequest(r: Request) Service {
        // SDK endpoint resolvers can elide the trailing slash on a service
        // URL. Do not reserve an S3 bucket name on unsigned bucket requests.
        if (r.method == .POST) {
            const target = r.header("x-amz-target");
            inline for (.{
                .{ "DynamoDB_20120810.", Service.ddb },
                .{ "AmazonSQS.", Service.sqs },
                .{ "AWSEvents.", Service.eventbridge },
                .{ "Kinesis_20131202.", Service.kinesis },
                .{ "AWSStepFunctions.", Service.sfn },
                .{ "S3Vectors.", Service.s3vectors },
                .{ "Logs_20140328.", Service.logs },
                .{ "Logs.", Service.logs },
                .{ "GraniteServiceVersion20100801.", Service.metrics },
                .{ "CloudWatch_20100801.", Service.metrics },
            }) |route_info| {
                if ((r.path.len == 0 or eq(r.path, @tagName(route_info[1]))) and starts(target, route_info[0])) return route_info[1];
            }
            if ((r.path.len == 0 or eq(r.path, "logs") or eq(r.path, "cloudwatchlogs")) and
                (starts(target, "Logs_20140328.") or starts(target, "Logs."))) return .logs;
            if ((r.path.len == 0 or eq(r.path, "metrics") or eq(r.path, "cloudwatch") or eq(r.path, "cloudwatchmetrics")) and
                (starts(target, "GraniteServiceVersion20100801.") or starts(target, "CloudWatch_20100801."))) return .metrics;
            if ((r.path.len == 0 or starts(r.path, "cloudwatch")) and
                std.mem.find(u8, r.body, "Action=") != null and
                std.ascii.eqlIgnoreCase(r.header("content-type"), "application/x-www-form-urlencoded")) return .metrics;
            if (starts(r.path, "000000000000/") or eq(r.path, "sqs")) return .sqs;
        }
        var parts = std.mem.splitScalar(u8, r.path, '/');
        const first = parts.first();
        if (parts.next() == null) return .s3;
        if (eq(first, "2015-03-31")) return .lambda;
        inline for (.{ Service.sqs, Service.ddb, Service.eventbridge, Service.kinesis, Service.sfn, Service.s3vectors, Service.logs, Service.metrics }) |svc| {
            if (eq(first, @tagName(svc))) return svc;
        }
        if (eq(first, "cloudwatchlogs")) return .logs;
        if (eq(first, "cloudwatch") or eq(first, "cloudwatchmetrics")) return .metrics;
        return .s3;
    }
};

fn operation(r: Request, svc: Service) S {
    const target = r.header("x-amz-target");
    const op = c.suffix(c.suffix(target, '.'), '#');
    if (svc == .s3vectors and op.len == 0) return c.suffix(std.mem.trimEnd(u8, r.path, "/"), '/');
    return op;
}

// Readers may borrow map entries concurrently. The same resolved operation
// is used for locking and dispatch. New operations default to exclusive.
fn readOnly(svc: Service, method: std.http.Method, op: S) bool {
    const readers: []const S = switch (svc) {
        .s3, .lambda => return method == .GET or method == .HEAD,
        .sqs => return false, // ReceiveMessage also mutates visibility and receipts.
        .ddb => &.{ "GetItem", "Query", "Scan", "ListTables", "DescribeTable", "ListTagsOfResource", "BatchGetItem", "TransactGetItems" },
        .eventbridge => &.{ "TestEventPattern", "DescribeEventBus", "DescribeRule", "ListEventBuses", "ListRules", "ListTargetsByRule" },
        .sfn => &.{ "ListExecutions", "ListStateMachines", "DescribeStateMachine", "DescribeExecution" },
        .kinesis => &.{ "ListStreams", "DescribeStream", "DescribeStreamSummary", "GetRecords", "GetShardIterator", "ListShards" },
        .s3vectors => &.{ "GetVectorBucket", "GetVectorIndex", "GetIndex", "GetVectors", "ListVectorBuckets", "ListVectorIndexes", "ListIndexes", "ListVectors", "QueryVectors", "SearchVectors" },
        .logs => &.{ "DescribeLogGroups", "DescribeLogStreams", "GetLogEvents", "FilterLogEvents", "ListTagsLogGroup", "ListTagsForResource" },
        .metrics => &.{ "ListMetrics", "GetMetricStatistics", "GetMetricData", "DescribeAlarms", "ListTagsForResource" },
    };
    for (readers) |name| if (eq(name, op)) return true;
    return false;
}

fn dispatch(db: *Store, a: A, io: Io, r: Request, svc: Service, op: S) !Response {
    switch (svc) {
        .lambda => return @import("lambda.zig").handle(db, a, io, r),
        .sqs => return @import("sqs.zig").handle(db, a, io, r),
        .s3 => return @import("s3.zig").handle(db, a, io, r),
        .ddb => return @import("dynamodb.zig").handle(db, a, op, r.body, io, !starts(r.path, "ddb/")),
        .eventbridge => return @import("events.zig").handle(db, a, op, null, io, r),
        .kinesis => return @import("kinesis.zig").handle(db, a, op, try c.requestObject(a, r.body), io, !starts(r.path, "kinesis/")),
        .sfn => return @import("states.zig").handle(db, a, op, try c.requestObject(a, r.body), io, !starts(r.path, "sfn/")),
        .s3vectors => return @import("vectors.zig").handle(db, a, op, r, io),
        .logs => return @import("logs.zig").handle(db, a, io, op, r, starts(r.path, "logs/") or starts(r.path, "cloudwatchlogs/") or eq(r.path, "cloudwatchlogs")),
        .metrics => return @import("metrics.zig").handle(db, a, io, op, r, (r.path.len == 0 and op.len == 0) or starts(r.path, "cloudwatch/") or starts(r.path, "cloudwatchmetrics/")),
    }
}

pub fn route(r: Request, db: *Store, a: A, io: Io) !Response {
    const svc = Service.fromRequest(r);
    if (db.credentials) |creds| {
        _ = signing.verify(a, r, creds, Io.Timestamp.now(io, .real).toSeconds()) catch |err| {
            if (err == error.OutOfMemory) return err;
            const code: S = switch (err) {
                error.Expired, error.AccessDenied => "AccessDenied",
                error.InvalidAccessKeyId => "InvalidAccessKeyId",
                error.PayloadMismatch => "XAmzContentSHA256Mismatch",
                else => "SignatureDoesNotMatch",
            };
            if (svc == .s3 or (svc == .sqs and r.header("x-amz-target").len == 0)) return failure(a, .forbidden, code);
            var result = try jerr(a, code);
            result.status = .forbidden;
            return result;
        };
    }
    const op = operation(r, svc);
    const shared = readOnly(svc, r.method, op);
    if (shared) try db.mutex.lockShared(io) else try db.mutex.lock(io);
    defer if (shared) db.mutex.unlockShared(io) else db.mutex.unlock(io);
    if (!shared) db.begin(a);
    var commit = false;
    defer if (!shared) db.finish(commit);
    var response = dispatch(db, a, io, r, svc, op) catch |err| switch (err) {
        error.OutOfMemory, error.StoreFull, error.Canceled => return err,
        else => switch (svc) {
            .s3, .sqs => try failure(a, .bad_request, "InvalidRequest"),
            .eventbridge => try @import("events.zig").fault(a, "SerializationException", "Failed to parse the request body."),
            .kinesis => try @import("kinesis.zig").invalid(a, "Malformed JSON request body."),
            .sfn => try @import("states.zig").invalid(a, "Malformed JSON request body."),
            .s3vectors => try @import("vectors.zig").invalid(a, "Invalid S3 Vectors request."),
            .lambda => try jerr(a, "InvalidParameterValueException"),
            .ddb => try @import("dynamodb.zig").invalid(a, "Invalid request body"),
            .logs => try @import("logs.zig").invalid(a, @errorName(err)),
            .metrics => try @import("metrics.zig").invalid(a, @errorName(err)),
        },
    };
    if (svc == .ddb) {
        if (!starts(r.path, "ddb/") or eq(op, "TransactWriteItems")) {
            try response.add(a, "x-amzn-RequestId", try c.uuid(a, io));
        } else if (eq(op, "TransactGetItems") and response.status == .bad_request) {
            const doc = try c.parse(a, response.body);
            try response.add(a, "x-amzn-ErrorType", c.suffix(c.text(doc, "__type"), '#'));
        }
    }
    if (svc == .metrics) {
        if (eq(response.mime, c.json11)) {
            try response.add(a, "x-amzn-RequestId", try c.uuid(a, io));
            if (@intFromEnum(response.status) >= 400) {
                const doc = try c.parse(a, response.body);
                try response.add(a, "x-amzn-ErrorType", c.suffix(c.text(doc, "__type"), '#'));
            }
        }
    } else if (svc == .kinesis or svc == .s3vectors or svc == .logs) {
        response.mime = if (svc == .s3vectors) "application/json" else c.json11;
        try response.add(a, "x-amzn-RequestId", try c.uuid(a, io));
        if (svc == .logs and @intFromEnum(response.status) >= 400) {
            const doc = try c.parse(a, response.body);
            try response.add(a, "x-amzn-ErrorType", c.suffix(c.text(doc, "__type"), '#'));
        }
    }
    if (!shared) {
        // Scheduled EventBridge rules fire lazily: at most one scan per
        // minute, inside whichever exclusive request crosses a boundary.
        // Running it after dispatch keeps a waiting long poll from finding
        // unrelated pending changes in its transaction.
        @import("scheduler.zig").tick(db, a, io, c.Io.Timestamp.now(io, .real).toSeconds()) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => {},
        };
    }
    if (!shared and @intFromEnum(response.status) < 400) {
        db.flush(io) catch |err| {
            std.log.err("snapshot failed: {s}", .{@errorName(err)});
            return failure(a, .internal_server_error, "SnapshotFailed");
        };
        commit = true;
    }
    return response;
}
