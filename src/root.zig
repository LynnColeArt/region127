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
pub const Runner = Job.Callback;
pub const Invocation = Job.Invocation;
pub const Result = Job.Result;

pub const Options = struct {
    /// Used when constructing local resource URLs.
    port: u16 = 9000,
    data_dir: ?S = null,
    /// Enabling host execution of uploaded Linux programs is for trusted code only.
    runtime_dir: ?S = null,
    credentials: ?signing.Credentials = null,
};

/// Move into one stable location before use. Do not copy a live instance.
/// Call deinit after outstanding request calls have returned.
pub const Emulator = struct {
    io: std.Io,
    store: c.Store,
    config: std.heap.ArenaAllocator,

    pub fn init(io: std.Io, options: Options) !Emulator {
        var self = Emulator{
            .io = io,
            .store = .{ .port = options.port },
            .config = std.heap.ArenaAllocator.init(c.heap),
        };
        errdefer self.deinit();
        const a = self.config.allocator();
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
            self.store.snapshot = try c.join(a, &.{ dir, c.Store.snapshot_name });
            try self.store.restore(io);
        }
        self.store.live = true;
        return self;
    }

    pub fn deinit(self: *Emulator) void {
        self.store.runtime_jobs.cancel(self.io);
        self.store.deinit();
        self.config.deinit();
        self.* = undefined;
    }

    /// Use one arena per request. Its input slices and arena must stay valid
    /// through response consumption. The emulator owns all retained state.
    pub fn request(self: *Emulator, arena: c.A, r: Request) !Response {
        if (r.body.len > 16 * 1024 * 1024) return c.failure(arena, .payload_too_large, "EntityTooLarge");
        return router.route(r, &self.store, arena, self.io);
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
