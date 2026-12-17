//! In-process entry point for tests that don't need an HTTP listener.
const std = @import("std");
const c = @import("core.zig");
const router = @import("router.zig");
const Job = @import("lambda_runner.zig");
const S = c.S;
pub const Request = c.Request;
pub const Response = c.Response;
pub const signing = @import("signing.zig");
pub const delivery = @import("delivery.zig");
pub const errmap = @import("errmap.zig");
pub const Runner = Job.Callback;
pub const Invocation = Job.Invocation;
pub const Result = Job.Result;

pub const Options = struct {
    /// Used when constructing local resource URLs.
    port: u16 = 9000,
    s3_region: S = "us-east-1",
    sqs_region: S = "us-east-1",
    data_dir: ?S = null,
    /// Enabling host execution of uploaded Linux programs is for trusted code only.
    runtime_dir: ?S = null,
    credentials: ?signing.Credentials = null,
    /// Retained-store ceilings. A null value removes that ceiling.
    max_store_bytes: ?usize = 512 * 1024 * 1024,
    max_entries: ?usize = 100_000,
    max_body_bytes: usize = 16 * 1024 * 1024,
    max_multipart_bytes: usize = 64 * 1024 * 1024,
    /// Keep large retained values in files under data_dir instead of the
    /// retained heap. S3 bodies are also streamed from those files. Requires
    /// data_dir.
    disk_storage: bool = false,
    blob_threshold: usize = 1024 * 1024,
    /// Run S3 in memory even with data_dir, like before durable S3 became
    /// the default. The other services keep their snapshot behavior.
    s3_volatile: bool = false,
};

/// Move into one stable location before use. Do not copy a live instance.
/// Call deinit after outstanding request calls have returned.
pub const Emulator = struct {
    io: std.Io,
    store: c.Store,
    config: std.heap.ArenaAllocator,
    owner: *StoreHeap,

    // A write can replace a value allocated by a different worker. Use a
    // single pool for retained data so free space is reusable across workers.
    // The store's exclusive lock serializes allocation, commit and rollback.
    // Requests and asynchronous jobs use their own separate allocators.
    const StoreHeap = std.heap.DebugAllocator(.{
        .thread_safe = false,
        .stack_trace_frames = 0,
        .safety = true,
        .enable_memory_limit = @import("builtin").is_test,
        .backing_allocator_zeroes = !@import("builtin").is_test,
    });

    fn copyRegion(a: c.A, region: S) !S {
        if (region.len == 0 or region.len > 64) return error.InvalidRegion;
        for (region) |b| if (!std.ascii.isAlphanumeric(b) and b != '-') return error.InvalidRegion;
        return a.dupe(u8, region);
    }

    pub fn init(io: std.Io, options: Options) !Emulator {
        // Keep the allocator at a stable address when returning the Emulator.
        const owner = try c.heap.create(StoreHeap);
        owner.* = .init;
        if (@import("builtin").is_test) {
            // Keep small-block checks enabled in both test modes. Only the
            // external instrumentation builds link libc for heap tracking.
            owner.backing_allocator = if (@import("builtin").link_libc) std.heap.c_allocator else std.testing.allocator;
        }
        var self = Emulator{
            .io = io,
            .store = .{
                .port = options.port,
                .map = .init(owner.allocator()),
                .io = io,
                .max_retained_bytes = options.max_store_bytes,
                .max_entries = options.max_entries,
                .max_body_bytes = options.max_body_bytes,
                .max_multipart_bytes = options.max_multipart_bytes,
                .blob_threshold = options.blob_threshold,
            },
            .config = std.heap.ArenaAllocator.init(c.heap),
            .owner = owner,
        };
        errdefer self.deinit();
        const a = self.config.allocator();
        self.store.s3_region = try copyRegion(a, options.s3_region);
        self.store.sqs_region = try copyRegion(a, options.sqs_region);
        if (options.runtime_dir) |path| {
            if (@import("builtin").os.tag != .linux) return error.UnsupportedPlatform;
            if (!std.fs.path.isAbsolute(path)) return error.InvalidTempDir;
            self.store.runtime_dir = try a.dupe(u8, path);
        }
        if (options.credentials) |creds| {
            if (creds.access_key.len == 0 or creds.secret.len == 0) return error.InvalidFixtureCredentials;
            self.store.credentials = .{ .access_key = try a.dupe(u8, creds.access_key), .secret = try a.dupe(u8, creds.secret) };
        }
        var temp = std.heap.ArenaAllocator.init(c.heap);
        defer temp.deinit();
        _ = try @import("events.zig").create(&self.store, temp.allocator(), io, "default");
        if (options.data_dir) |dir| {
            if (dir.len == 0) return error.InvalidDataDirectory;
            try std.Io.Dir.cwd().createDirPath(io, dir);
            if (!options.s3_volatile) {
                const s3_objects = try c.join(a, &.{ dir, "s3-objects" });
                try std.Io.Dir.cwd().createDirPath(io, s3_objects);
                self.store.s3_dir = s3_objects;
            }
            if (options.disk_storage) {
                const blobs = try c.join(a, &.{ dir, ".s3-blobs" });
                try std.Io.Dir.cwd().createDirPath(io, blobs);
                var folder = try std.Io.Dir.cwd().openDir(io, blobs, .{ .iterate = true });
                defer folder.close(io);
                var it = folder.iterate();
                while (try it.next(io)) |item| if (item.kind == .file)
                    folder.deleteFile(io, item.name) catch {};
                self.store.blob_dir = blobs;
            }
            self.store.snapshot = try c.Store.snapshotPath(a, io, dir);
            try self.store.restore(io);
            try self.store.restoreS3(io);
        } else if (options.disk_storage) return error.DiskStorageRequiresDataDirectory;
        self.store.live = true;
        return self;
    }

    pub fn deinit(self: *Emulator) void {
        self.store.runtime_jobs.cancel(self.io);
        self.store.deinit();
        const check = self.owner.deinit();
        std.debug.assert(check == .ok);
        c.heap.destroy(self.owner);
        self.config.deinit();
        self.* = undefined;
    }

    /// Use one arena per request. Its input slices and arena must stay valid
    /// through response consumption. The emulator owns all retained state.
    pub fn request(self: *Emulator, arena: c.A, r: Request) !Response {
        if (r.body.len > self.store.max_body_bytes) return c.failure(arena, .payload_too_large, "EntityTooLarge");
        var response = try router.route(r, &self.store, arena, self.io);
        if (response.file) |fb| {
            defer fb.file.close(self.io);
            if (r.method == .HEAD) {
                response.file = null;
                return response;
            }
            const bytes = try arena.alloc(u8, fb.len);
            const read = try fb.file.readPositionalAll(self.io, bytes, fb.offset);
            if (read != fb.len) return error.ShortRead;
            response.body = bytes;
            response.file = null;
        }
        return response;
    }

    /// Register or replace an in-process Lambda runtime. The callback must
    /// be thread-safe and is responsible for its own execution deadline.
    pub fn registerRunner(self: *Emulator, runtime: S, callback: Runner) !void {
        if (runtime.len == 0 or runtime.len > 256) return error.InvalidRuntime;
        try self.store.mutex.lock(self.io);
        defer self.store.mutex.unlock(self.io);
        const a = self.config.allocator();
        if (self.store.runners.getPtr(runtime)) |existing| {
            existing.* = callback;
        } else try self.store.runners.put(a, try a.dupe(u8, runtime), callback);
    }

    /// After finishing submissions, join all asynchronous Lambda events
    /// before inspecting their side effects or dropping application state.
    pub fn waitForIdle(self: *Emulator) !void {
        try self.store.runtime_jobs.await(self.io);
    }
};

test "separate emulators keep state private across arena resets" {
    const t = std.testing;
    var app = try Emulator.init(t.io, .{});
    defer app.deinit();
    var other = try Emulator.init(t.io, .{});
    defer other.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const put = Request{ .method = .PUT, .path = "sample", .query = "" };
    try t.expectEqual(.ok, (try app.request(a, put)).status);
    _ = arena.reset(.free_all);
    const head = Request{ .method = .HEAD, .path = "sample", .query = "" };
    try t.expectEqual(.ok, (try app.request(a, head)).status);
    try t.expectEqual(.not_found, (try other.request(a, head)).status);
}

test "custom Lambda callbacks support both invocation modes and own async input" {
    const t = std.testing;
    const runtime = struct {
        var calls = std.atomic.Value(u32).init(0);
        fn invoke(a: c.A, io: std.Io, job: Invocation) anyerror!Result {
            try io.sleep(.fromMilliseconds(5), .awake);
            if (!c.eq(job.event, "world") or job.request_id.len != 36) return error.BadEvent;
            _ = calls.fetchAdd(1, .monotonic);
            return .{ .body = try c.fmt(a, "hello {s}", .{job.event}), .logs = "ok" };
        }
    };
    var app = try Emulator.init(t.io, .{});
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try app.registerRunner("custom", runtime.invoke);
    const base = "2015-03-31/functions";
    const created = try app.request(a, .{ .method = .POST, .path = base, .query = "", .body =
        \\{"FunctionName":"hello","Runtime":"custom","Code":{"ZipFile":"UEsFBgAAAAAAAAAAAAAAAAAAAAAAAA=="}}
    });
    try t.expectEqual(.created, created.status);
    var r = Request{ .method = .POST, .path = base ++ "/hello/invocations", .query = "", .body = try a.dupe(u8, "world") };
    try t.expectEqualStrings("hello world", (try app.request(a, r)).body);
    try r.headers.append(a, .{ .name = "x-amz-invocation-type", .value = "Event" });
    try t.expectEqual(.accepted, (try app.request(a, r)).status);
    _ = arena.reset(.free_all);
    _ = try app.request(a, .{ .method = .DELETE, .path = base ++ "/hello", .query = "" });
    try app.waitForIdle();
    try t.expectEqual(2, runtime.calls.load(.monotonic));
}

test "all services own their state after the caller frees each request" {
    const t = std.testing;
    var app = try Emulator.init(t.io, .{});
    defer app.deinit();
    const Case = struct {
        method: std.http.Method = .POST,
        path: S,
        target: S = "",
        body: S = "",
        contains: S = "",
    };
    const steps = [_]Case{
        .{ .method = .PUT, .path = "one" },
        .{ .method = .PUT, .path = "one/file", .body = "binary\x00bytes\xff" },
        .{ .path = "ddb/", .target = "DynamoDB_20120810.CreateTable", .body =
        \\{"TableName":"books","KeySchema":[{"AttributeName":"id","KeyType":"HASH"}],"AttributeDefinitions":[{"AttributeName":"id","AttributeType":"S"}]}
        },
        .{ .path = "ddb/", .target = "DynamoDB_20120810.PutItem", .body =
        \\{"TableName":"books","Item":{"id":{"S":"test"},"title":{"S":"Huckleberry Finn"}}}
        },
        .{ .path = "sqs/", .body = "Action=CreateQueue&QueueName=owned", .contains = "http://127.0.0.1:9000/000000000000/owned" },
        .{ .path = "sqs/owned", .body = "Action=SendMessage&MessageBody=queued" },
        .{ .path = "s3vectors/", .target = "S3Vectors.CreateVectorBucket", .body =
        \\{"vectorBucketName":"sample-bucket"}
        },
        .{ .path = "s3vectors/", .target = "S3Vectors.CreateVectorIndex", .body =
        \\{"vectorBucketName":"sample-bucket","indexName":"main","dimension":2}
        },
        .{ .path = "s3vectors/", .target = "S3Vectors.PutVectors", .body =
        \\{"vectorBucketName":"sample-bucket","indexName":"main","vectors":[{"key":"xy","data":[1,2],"metadata":{"color":"red"}}]}
        },
        .{ .path = "eventbridge/", .target = "AWSEvents.PutRule", .body =
        \\{"Name":"my-rule","Description":"watching","EventPattern":"{\"source\":[\"owner\"]}"}
        },
        .{ .path = "kinesis/", .target = "Kinesis_20131202.CreateStream", .body =
        \\{"StreamName":"queue-logs","ShardCount":1}
        },
        .{ .path = "kinesis/", .target = "Kinesis_20131202.PutRecord", .body =
        \\{"StreamName":"queue-logs","PartitionKey":"id","Data":"value"}
        },
        .{ .path = "sfn/", .target = "AWSStepFunctions.CreateStateMachine", .body =
        \\{"name":"workflow","definition":"{\"StartAt\":\"ok\",\"States\":{\"ok\":{\"Type\":\"Succeed\"}}}"}
        },
        .{ .path = "2015-03-31/functions", .body =
        \\{"FunctionName":"hello","Runtime":"floci/echo","Code":{"ZipFile":"UEsFBgAAAAAAAAAAAAAAAAAAAAAAAA=="}}
        },
        .{ .method = .GET, .path = "2015-03-31/functions/hello", .contains = "http://127.0.0.1:9000/2015-03-31/functions/hello/code" },
        .{ .method = .GET, .path = "one/file", .contains = "binary\x00bytes\xff" },
        .{ .path = "ddb/", .target = "DynamoDB_20120810.GetItem", .body =
        \\{"TableName":"books","Key":{"id":{"S":"test"}}}
        , .contains = "Huckleberry Finn" },
        .{ .path = "sqs/owned", .body = "Action=ReceiveMessage", .contains = "queued" },
        .{ .path = "s3vectors/", .target = "S3Vectors.GetVectors", .body =
        \\{"vectorBucketName":"sample-bucket","indexName":"main","keys":["xy"],"returnData":true}
        , .contains = "red" },
        .{ .path = "eventbridge/", .target = "AWSEvents.DescribeRule", .body =
        \\{"Name":"my-rule"}
        , .contains = "watching" },
        .{ .path = "kinesis/", .target = "Kinesis_20131202.ListStreams", .body = "{}", .contains = "queue-logs" },
        .{ .path = "sfn/", .target = "AWSStepFunctions.ListStateMachines", .body = "{}", .contains = "workflow" },
        .{ .path = "2015-03-31/functions/hello/invocations", .body = "invoked", .contains = "invoked" },
    };
    for (steps) |step| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var request = Request{ .method = step.method, .path = try a.dupe(u8, step.path), .query = "", .body = try a.dupe(u8, step.body) };
        if (step.target.len > 0) try request.headers.append(a, .{ .name = "x-amz-target", .value = try a.dupe(u8, step.target) });
        const response = try app.request(a, request);
        errdefer std.debug.print("{s} {s}: {s}\n", .{ step.path, step.target, response.body });
        try t.expect(response.status.class() == .success);
        try t.expect(std.mem.find(u8, response.body, step.contains) != null);
    }
}
