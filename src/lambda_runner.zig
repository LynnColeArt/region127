// Optional Linux runner for trusted provided.* packages. No uploaded
// program can be started unless the server owner explicitly opts in.
// Private working directories and a clean environment are not a sandbox.
const std = @import("std");
const c = @import("core.zig");
const archive = @import("lambda_zip.zig");
const A = c.A;
const S = c.S;
const V = c.V;
const Io = c.Io;
const linux = std.os.linux;
const max_payload = 6 * 1024 * 1024;
const max_log = 1024 * 1024;
pub const Job = @This();

callback: ?Callback = null,
root: S,
config: S,
code: S,
event: S,
request_id: S,
client_context: S,

/// The callback receives an isolated copy of the input, including ZIP bytes
/// and JSON configuration. Return static data or allocate it in the job arena.
pub const Callback = *const fn (a: A, io: Io, invocation: Invocation) anyerror!Result;
pub const Invocation = struct {
    config: S,
    code: S,
    event: S,
    request_id: S,
    client_context: S,
};

pub const Result = struct {
    body: S = "",
    logs: S = "",
    failure: ?S = null,

    fn fail(a: A, code: S, message: S, logs: S) !Result {
        const msg = if (std.unicode.utf8ValidateSlice(message)) message else "invalid UTF-8 in handler diagnostics";
        return .{ .body = try c.encode(a, .{ .errorType = code, .errorMessage = msg }), .logs = logs, .failure = code };
    }
};
pub fn tail(bytes: S) S {
    return bytes[bytes.len -| 4096..];
}

pub fn clone(self: Job, a: A) !Job {
    return .{ .root = self.root, .callback = self.callback, .config = try a.dupe(u8, self.config), .code = try a.dupe(u8, self.code), .event = try a.dupe(u8, self.event), .request_id = try a.dupe(u8, self.request_id), .client_context = try a.dupe(u8, self.client_context) };
}
pub fn runAsync(self: Job, io: Io, db: *c.Store, owned: std.heap.ArenaAllocator) Io.Cancelable!void {
    defer _ = db.active_runtimes.fetchSub(1, .monotonic);
    var arena = owned;
    defer arena.deinit();
    _ = self.execute(arena.allocator(), io) catch |err| {
        std.log.warn("asynchronous Lambda runner failed ({s})", .{@errorName(err)});
    };
}

fn put(map: *std.process.Environ.Map, key: S, value: S) !void {
    if (key.len == 0 or std.mem.findAny(u8, key, "=\x00") != null or std.mem.findScalar(u8, value, 0) != null) return error.InvalidEnvironment;
    try map.put(key, value);
}
fn environment(self: Job, a: A, cfg: V, timeout: usize, work: S) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(a);
    try put(&env, "PATH", "/usr/bin:/bin");
    try put(&env, "TMPDIR", work);
    try put(&env, "HOME", work);
    try put(&env, "FLOCI", "1");
    try put(&env, "FLOCI_EXECUTION_MODEL", "in-process");
    try put(&env, "AWS_REGION", "us-east-1");
    try put(&env, "AWS_DEFAULT_REGION", "us-east-1");
    try put(&env, "AWS_LAMBDA_FUNCTION_NAME", try c.str(cfg, "FunctionName"));
    try put(&env, "AWS_LAMBDA_FUNCTION_VERSION", "$LATEST");
    try put(&env, "AWS_LAMBDA_FUNCTION_MEMORY_SIZE", try c.fmt(a, "{d}", .{try c.number(cfg, "MemorySize", 128, 10240)}));
    try put(&env, "AWS_LAMBDA_FUNCTION_TIMEOUT", try c.fmt(a, "{d}", .{timeout}));
    try put(&env, "AWS_REQUEST_ID", self.request_id);
    try put(&env, "_HANDLER", try c.str(cfg, "Handler"));
    const vars = c.get(c.get(cfg, "Environment"), "Variables");
    if (vars == .object) {
        var it = vars.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != .string) return error.InvalidEnvironment;
            try put(&env, kv.key_ptr.*, kv.value_ptr.string);
        }
    }
    if (self.client_context.len > 0) try put(&env, "floci_client_context", self.client_context);
    return env;
}

pub fn execute(self: Job, a: A, io: Io) !Result {
    if (self.callback) |callback| {
        const result = try callback(a, io, .{
            .config = self.config,
            .code = self.code,
            .event = self.event,
            .request_id = self.request_id,
            .client_context = self.client_context,
        });
        if (result.body.len > max_payload or result.logs.len > max_log) return error.OutputTooLarge;
        return result;
    }
    if (@import("builtin").os.tag != .linux) return error.UnsupportedPlatform;
    const cfg = try c.parse(a, self.config);
    const timeout = try c.number(cfg, "Timeout", 1, 900);
    const deadline = Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(@intCast(timeout)));
    const temp = try Io.Dir.openDirAbsolute(io, self.root, .{});
    defer temp.close(io);
    const name = try c.fmt(a, "region127-{s}", .{try c.uuid(a, io)});
    try temp.createDir(io, name, .fromMode(0o700));
    defer temp.deleteTree(io, name) catch |err| std.log.warn("runtime directory cleanup failed ({s})", .{@errorName(err)});
    const dir = try temp.openDir(io, name, .{ .follow_symlinks = false });
    defer dir.close(io);
    // Reopen before unlinking for a fresh read offset. No pipe can deadlock
    // when a handler writes its response before reading the input.
    try dir.writeFile(io, .{ .sub_path = "event", .data = self.event, .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) } });
    const input = try dir.openFile(io, "event", .{});
    defer input.close(io);
    try dir.deleteFile(io, "event");
    if (!try archive.unpack(a, io, self.code, dir)) return Result.fail(a, "HandlerError", "bootstrap not found in the code package", "");
    const work = try c.join(a, &.{ self.root, name });
    var env = try self.environment(a, cfg, timeout, work);
    defer env.deinit();
    var child = std.process.spawn(io, .{
        .argv = &.{"./bootstrap"},
        .cwd = .{ .dir = dir },
        .environ_map = &env,
        .stdin = .{ .file = input },
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch |err| return Result.fail(a, "HandlerError", try c.fmt(a, "bootstrap exited abnormally: {s}", .{@errorName(err)}), "");
    defer {
        // Only signal the dedicated process group while its leader is still
        // ours and has not been reaped. This also stops its child processes.
        if (child.id) |pid| {
            std.posix.kill(-pid, .KILL) catch {};
            child.kill(io);
        }
    }
    var output = [_]std.ArrayList(u8){ .empty, .empty };
    collect(a, io, &child, deadline, &output) catch |err| switch (err) {
        error.Timeout => return Result.fail(a, "TimeoutError", try c.fmt(a, "handler exceeded {d} seconds", .{timeout}), tail(output[1].items)),
        error.OutputTooLarge => return Result.fail(a, "HandlerError", "bootstrap exceeded output limit", tail(output[1].items)),
        else => return err,
    };
    // The pidfd is readable and both pipes are drained. Reap the child.
    const term = try child.wait(io);
    const logs = tail(output[1].items);
    if (term == .exited and term.exited == 0) return .{ .body = output[0].items, .logs = logs };
    const message = std.mem.trim(u8, logs, " \n\t\r");
    const cause = if (message.len != 0) message else if (term == .exited) try c.fmt(a, "exit status {d}", .{term.exited}) else "bootstrap terminated";
    return Result.fail(a, "HandlerError", try c.fmt(a, "bootstrap exited abnormally: {s}", .{cause}), tail(try c.fmt(a, "{s}bootstrap failure: {s}", .{ logs, cause })));
}

/// Monitor process exit concurrently with both pipes. A handler that closes
/// stdout and stderr before it hangs is still subject to the same deadline.
fn collect(a: A, io: Io, child: *std.process.Child, deadline: Io.Timestamp, output: *[2]std.ArrayList(u8)) !void {
    const raw = linux.pidfd_open(child.id.?, 0);
    if (linux.errno(raw) != .SUCCESS) return error.PidfdUnavailable;
    const pidfd: linux.fd_t = @intCast(raw);
    defer _ = linux.close(pidfd);
    const files = [_]Io.File{ child.stdout.?, child.stderr.? };
    var fds = [_]std.posix.pollfd{
        .{ .fd = files[0].handle, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = files[1].handle, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 },
    };
    while (fds[0].fd >= 0 or fds[1].fd >= 0 or fds[2].fd >= 0) {
        const left = Io.Timestamp.now(io, .awake).durationTo(deadline).toMilliseconds();
        if (left <= 0) return error.Timeout;
        try io.checkCancel();
        if (try std.posix.poll(&fds, @intCast(@min(left, 200))) == 0) continue;
        if (fds[2].revents != 0) fds[2].fd = -1;
        for (files, 0..) |file, i| {
            if (fds[i].fd < 0 or fds[i].revents == 0) continue;
            var buf: [8192]u8 = undefined;
            const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                error.EndOfStream => {
                    fds[i].fd = -1;
                    continue;
                },
                else => return err,
            };
            const max: usize = if (i == 0) max_payload else max_log;
            if (n > max - output[i].items.len) return error.OutputTooLarge;
            try output[i].appendSlice(a, buf[0..n]);
        }
    }
}
