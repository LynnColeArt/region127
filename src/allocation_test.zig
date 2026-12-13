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

test "S3 reads own one coherent version throughout concurrent replacements" {
    const Object = struct {
        const path = "photos/shared";
        const a_body = "a" ** 8192;
        const b_body = "b" ** 8192;

        fn write(app: *api.Emulator, start_b: bool, count: usize) !void {
            var tmp = std.heap.ArenaAllocator.init(t.allocator);
            defer tmp.deinit();
            const a = tmp.allocator();
            for (0..count) |i| {
                defer _ = tmp.reset(.free_all);
                const b = if (i % 2 == 0) start_b else !start_b;
                var req = api.Request{ .method = .PUT, .path = path, .query = "", .body = if (b) b_body else a_body };
                try req.headers.append(a, .{ .name = "content-type", .value = if (b) "image/b" else "image/a" });
                try req.headers.append(a, .{ .name = "x-amz-meta-revision", .value = if (b) "two" else "one" });
                try t.expectEqual(.ok, (try app.request(a, req)).status);
            }
        }

        fn runWriter(app: *api.Emulator, start_b: bool, result: *anyerror!void) void {
            result.* = write(app, start_b, 32);
        }

        fn read(app: *api.Emulator, a: A) !api.Response {
            return app.request(a, .{ .method = .GET, .path = path, .query = "" });
        }

        fn check(res: api.Response) !void {
            try t.expectEqual(.ok, res.status);
            const b = c.eq(res.body, b_body);
            if (!b) try t.expectEqualStrings(a_body, res.body);
            try t.expectEqualStrings(if (b) "image/b" else "image/a", res.mime);
            var digest: [16]u8 = undefined;
            std.crypto.hash.Md5.hash(res.body, &digest, .{});
            try t.expectEqualStrings(&("\"".* ++ std.fmt.bytesToHex(digest, .lower) ++ "\"".*), res.etag.?);
            for (res.headers.items) |h| {
                if (c.eq(h.name, "x-amz-meta-revision")) {
                    return t.expectEqualStrings(if (b) "two" else "one", h.value);
                }
            }
            return error.MissingMetadata;
        }
    };
    var held = std.heap.ArenaAllocator.init(t.allocator);
    defer held.deinit();
    const first = blk: {
        var app = try api.Emulator.init(t.io, .{});
        defer app.deinit();
        _ = try app.request(held.allocator(), .{ .method = .PUT, .path = "photos", .query = "" });
        try Object.write(&app, false, 1);
        const initial = try Object.read(&app, held.allocator());
        var left_result: anyerror!void = error.WriterDidNotRun;
        var right_result: anyerror!void = error.WriterDidNotRun;
        {
            // Join before inspecting results, even if a read or spawn fails.
            const left = try std.Thread.spawn(.{}, Object.runWriter, .{ &app, false, &left_result });
            defer left.join();
            const right = try std.Thread.spawn(.{}, Object.runWriter, .{ &app, true, &right_result });
            defer right.join();
            var scratch = std.heap.ArenaAllocator.init(t.allocator);
            defer scratch.deinit();
            for (0..64) |_| {
                defer _ = scratch.reset(.free_all);
                try Object.check(try Object.read(&app, scratch.allocator()));
            }
        }
        try left_result;
        try right_result;
        break :blk initial;
    };
    // The original request and its response arena are still live. Even
    // destroying the store must not invalidate any of these response slices.
    try t.expectEqualStrings(Object.a_body, first.body);
    try Object.check(first);
}

test "rotating object sizes releases every store allocation after delete" {
    var app = try api.Emulator.init(t.io, .{});
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blob = try t.allocator.alloc(u8, 256 * 1024);
    defer t.allocator.free(blob);
    @memset(blob, 0x5a);
    _ = try app.request(a, .{ .method = .PUT, .path = "images", .query = "" });
    const bytes = app.store.retained;
    const count = app.store.map.count();
    const allocated = app.owner.total_requested_bytes;
    for (0..4) |_| {
        for ([_]usize{ 1, 16, 64, 256 }) |kib| {
            defer _ = arena.reset(.free_all);
            const item = blob[0 .. kib * 1024];
            const upload = try app.request(a, .{ .method = .PUT, .path = "images/item", .query = "", .body = item });
            try t.expectEqual(.ok, upload.status);
            try t.expect(app.owner.total_requested_bytes >= allocated + item.len);
            const removed = try app.request(a, .{ .method = .DELETE, .path = "images/item", .query = "" });
            try t.expectEqual(.no_content, removed.status);
            try t.expectEqual(count, app.store.map.count());
            try t.expectEqual(bytes, app.store.retained);
            try t.expectEqual(allocated, app.owner.total_requested_bytes);
        }
    }
}
