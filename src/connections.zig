// One deadline monitor bounds idle, partial-read, and blocked-write socket
// lifetimes. A handler performing a long poll or a local invocation has no
// socket deadline while it runs. The monitor never closes a descriptor.
const std = @import("std");
const Io = std.Io;
const Pool = @This();
const capacity = 64;

timeout_ms: i64 = 15000,
mutex: Io.Mutex = .init,
free: Io.Semaphore = .{ .permits = capacity },
entries: [capacity]Entry = @splat(.{}),

pub const Entry = struct {
    // stream is accessed under the pool mutex only. Each client separately
    // owns its copy of the stream until release.
    stream: ?Io.net.Stream = null,
    deadline_ms: std.atomic.Value(i64) = .init(0),

    pub fn arm(self: *Entry, io: Io, timeout_ms: i64) void {
        self.deadline_ms.store(now(io) + timeout_ms, .release);
    }
    pub fn disarm(self: *Entry) void {
        self.deadline_ms.store(0, .release);
    }
};

fn now(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

pub fn acquire(self: *Pool, io: Io, stream: Io.net.Stream) *Entry {
    self.free.waitUncancelable(io);
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    for (&self.entries) |*entry| {
        if (entry.stream == null) {
            entry.stream = stream;
            return entry;
        }
    }
    unreachable; // The semaphore reserves a free entry.
}

pub fn release(self: *Pool, io: Io, entry: *Entry) void {
    self.mutex.lockUncancelable(io);
    const stream = entry.stream.?;
    entry.stream = null;
    entry.disarm();
    self.mutex.unlock(io);
    stream.close(io);
    self.free.post(io);
}

pub fn monitor(self: *Pool, io: Io) Io.Cancelable!void {
    while (true) {
        try io.sleep(.fromMilliseconds(@min(250, self.timeout_ms)), .awake);
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const t = now(io);
        for (&self.entries) |*entry| {
            const stream = entry.stream orelse continue;
            const limit = entry.deadline_ms.load(.acquire);
            if (limit == 0 or limit > t) continue;
            // A request can finish while the monitor is inspecting its slot.
            if (entry.deadline_ms.cmpxchgStrong(limit, 0, .acq_rel, .acquire) != null) continue;
            stream.shutdown(io, .both) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => {},
            };
        }
    }
}
