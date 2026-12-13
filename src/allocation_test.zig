// Fail each allocation visible to a request (including allocations inside
// already-reserved arena pages). A failed request must leave no partial
// state. The store allocator has its own exhaustive tests in core.zig.
const std = @import("std");
const api = @import("root.zig");
const c = @import("core.zig");
const t = std.testing;
const A = c.A;
const S = c.S;

const Step = struct {
    path: S,
    body: S = "",
    target: S = "",
    method: std.http.Method = .POST,
    tagging: S = "",

    fn run(step: Step, app: *api.Emulator, a: A) !api.Response {
        var req = api.Request{ .method = step.method, .path = step.path, .query = "", .body = step.body };
        if (step.target.len > 0) try req.headers.append(a, .{ .name = "x-amz-target", .value = step.target });
        if (step.tagging.len > 0) try req.headers.append(a, .{ .name = "x-amz-tagging", .value = step.tagging });
        return app.request(a, req);
    }
};

const Record = struct {
    key: S,
    data: S,
    mime: S,
    tag: S,
    modified_ms: i64,
    coordinates: []const f32,
};

// Capture test-only snapshots between calls when there are no concurrent jobs.
fn records(a: A, store: *c.Store) ![]Record {
    const keys = try store.keys(a, "");
    const result = try a.alloc(Record, keys.len);
    for (keys, result) |key, *record| {
        const entry = store.map.get(key).?;
        record.* = .{
            .key = try a.dupe(u8, key),
            .data = try a.dupe(u8, entry.data),
            .mime = try a.dupe(u8, entry.mime),
            .tag = try a.dupe(u8, entry.etag()),
            .modified_ms = entry.modified_ms,
            .coordinates = try a.dupe(f32, entry.coordinates),
        };
    }
    return result;
}

fn checkRequest(setup: []const Step, target: Step) !void {
    var app = try api.Emulator.init(t.io, .{});
    defer app.deinit();
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    for (setup) |step| {
        defer _ = scratch.reset(.free_all);
        const response = try step.run(&app, a);
        try t.expectEqual(.success, response.status.class());
    }
    var original = std.heap.ArenaAllocator.init(t.allocator);
    defer original.deinit();
    const before = try records(original.allocator(), &app.store);
    const retained = app.store.retained;
    var index: usize = 0;
    while (true) : (index += 1) {
        errdefer std.debug.print("request {s} {s} at allocation {d}\n", .{ target.path, target.target, index });
        var failing = t.FailingAllocator.init(a, .{ .fail_index = index, .resize_fail_index = 0 });
        if (target.run(&app, failing.allocator())) |res| {
            if (res.status.class() == .success) {
                try t.expect(!failing.has_induced_failure);
                try t.expect(index > 0);
                return;
            }
        } else |err| try t.expectEqual(error.OutOfMemory, err);
        try t.expect(failing.has_induced_failure);
        _ = scratch.reset(.free_all);
        try t.expect(app.store.journal == null);
        try t.expectEqual(retained, app.store.retained);
        try t.expectEqualDeep(before, try records(a, &app.store));
        _ = scratch.reset(.free_all);
    }
}

test "allocation failures during an S3 overwrite preserve data and tags" {
    try checkRequest(&.{
        .{ .method = .PUT, .path = "photos" },
        .{ .method = .PUT, .path = "photos/a", .body = "first", .tagging = "name=old" },
    }, .{ .method = .PUT, .path = "photos/a", .body = "second\xff\x00", .tagging = "name=new&version=2" });
}

test "allocation failures roll back DynamoDB transactions through response generation" {
    try checkRequest(&.{
        .{ .path = "ddb/", .target = "DynamoDB_20120810.CreateTable", .body =
        \\{"TableName":"docs","KeySchema":[{"AttributeName":"id","KeyType":"HASH"}],"AttributeDefinitions":[{"AttributeName":"id","AttributeType":"S"}]}
        },
        .{ .path = "ddb/", .target = "DynamoDB_20120810.PutItem", .body =
        \\{"TableName":"docs","Item":{"id":{"S":"one"}}}
        },
    }, .{ .path = "ddb/", .target = "DynamoDB_20120810.TransactWriteItems", .body =
        \\{"TransactItems":[{"Delete":{"TableName":"docs","Key":{"id":{"S":"one"}}}},{"Put":{"TableName":"docs","Item":{"id":{"S":"two"}}}}]}
    });
}

test "allocation failures preserve SQS visibility and receipts during two-message checkout" {
    try checkRequest(&.{
        .{ .path = "sqs/", .body = "Action=CreateQueue&QueueName=work" },
        .{ .path = "sqs/work", .body = "Action=SendMessage&MessageBody=one" },
        .{ .path = "sqs/work", .body = "Action=SendMessage&MessageBody=two" },
    }, .{ .path = "sqs/work", .body = "Action=ReceiveMessage&MaxNumberOfMessages=2" });
}

test "allocation failures during vector batch replacement preserve coordinates and metadata" {
    try checkRequest(&.{
        .{ .path = "s3vectors/", .target = "S3Vectors.CreateVectorBucket", .body =
        \\{"vectorBucketName":"docs"}
        },
        .{ .path = "s3vectors/", .target = "S3Vectors.CreateVectorIndex", .body =
        \\{"vectorBucketName":"docs","indexName":"xyz","dimension":2}
        },
        .{ .path = "s3vectors/", .target = "S3Vectors.PutVectors", .body =
        \\{"vectorBucketName":"docs","indexName":"xyz","vectors":[{"key":"a","data":[0,1]}]}
        },
    }, .{ .path = "s3vectors/", .target = "S3Vectors.PutVectors", .body =
        \\{"vectorBucketName":"docs","indexName":"xyz","vectors":[{"key":"a","data":[1,0]},{"key":"b","data":[2,3],"metadata":{"n":2}}]}
    });
}

test "allocation failures leave no partially delivered event" {
    try checkRequest(&.{
        .{ .path = "sqs/", .body = "Action=CreateQueue&QueueName=work" },
        .{ .path = "eventbridge/", .target = "AWSEvents.PutRule", .body =
        \\{"Name":"changes","EventPattern":"{\"source\":[\"app\"]}"}
        },
        .{ .path = "eventbridge/", .target = "AWSEvents.PutTargets", .body =
        \\{"Rule":"changes","Targets":[{"Id":"one","Arn":"arn:aws:sqs:us-east-1:000000000000:work"},{"Id":"two","Arn":"arn:aws:sqs:us-east-1:000000000000:work","InputPath":"$.detail"}]}
        },
    }, .{ .path = "eventbridge/", .target = "AWSEvents.PutEvents", .body =
        \\{"Entries":[{"Source":"app","DetailType":"test","Detail":"{\"n\":4}"}]}
    });
}

test "allocation failures do not consume partial Kinesis batches or advance shards" {
    try checkRequest(&.{
        .{ .path = "kinesis/", .target = "Kinesis_20131202.CreateStream", .body =
        \\{"StreamName":"updates","ShardCount":2}
        },
    }, .{ .path = "kinesis/", .target = "Kinesis_20131202.PutRecords", .body =
        \\{"StreamName":"updates","Records":[{"PartitionKey":"a","Data":"one"},{"PartitionKey":"b","Data":"two"}]}
    });
}

test "allocation failures release Lambda configuration, tags and ZIP bytes" {
    try checkRequest(&.{}, .{ .path = "2015-03-31/functions", .body =
        \\{"FunctionName":"hello","Runtime":"floci/echo","Tags":{"tag":"one"},"Code":{"ZipFile":"UEsFBgAAAAAAAAAAAAAAAAAAAAAAAA=="}}
    });
}

test "allocation failures leave no Step Functions execution" {
    try checkRequest(&.{
        .{ .path = "sfn/", .target = "AWSStepFunctions.CreateStateMachine", .body =
        \\{"name":"hello","definition":"{\"StartAt\":\"ok\",\"States\":{\"ok\":{\"Type\":\"Succeed\"}}}"}
        },
    }, .{ .path = "sfn/", .target = "AWSStepFunctions.StartExecution", .body =
        \\{"stateMachineArn":"arn:aws:states:us-east-1:000000000000:stateMachine:hello","name":"first","input":"{\"name\":\"world\"}"}
    });
}
