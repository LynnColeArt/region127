const std = @import("std");
pub const Io = std.Io;
pub const A = std.mem.Allocator;
pub const S = []const u8;
pub const heap = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;
pub const fmt = std.fmt.allocPrint;
pub const V = std.json.Value;
/// All request and response slices live in the caller's arena, or are static.
/// Headers are copied before the HTTP parser begins consuming the request body.
pub const Request = struct {
    method: std.http.Method,
    path: S,
    raw_path: ?S = null,
    query: S,
    headers: std.ArrayList(std.http.Header) = .empty,
    body: S = "",

    pub fn header(self: Request, key: S) S {
        for (self.headers.items) |entry| if (std.ascii.eqlIgnoreCase(entry.name, key)) return entry.value;
        return "";
    }
    pub fn contentType(self: Request) S {
        const value = self.header("content-type");
        return if (value.len == 0) "application/octet-stream" else value;
    }
};

pub const Response = struct {
    headers: std.ArrayList(std.http.Header) = .empty,

    status: std.http.Status = .ok,
    body: S = "",
    mime: S = "application/xml",
    etag: ?S = null,
    range: ?S = null,

    pub fn add(self: *Response, a: A, name: S, value: S) !void {
        if (name.len == 0 or std.mem.findAny(u8, name, "\r\n: ") != null or std.mem.findAny(u8, value, "\r\n") != null) return error.InvalidHeader;
        try self.headers.append(a, .{ .name = name, .value = value });
    }
};
pub const Entry = struct {
    data: S,
    mime: S,
    modified_ms: i64 = 0,
    tag: [40]u8 = undefined,
    len: usize = 0,
    pub fn setTag(self: *Entry, value: S) !void {
        if (value.len > self.tag.len) return error.Invalid;
        @memcpy(self.tag[0..value.len], value);
        self.len = value.len;
    }
    pub fn etag(self: *const Entry) S {
        return self.tag[0..self.len];
    }
    pub fn free(self: Entry) void {
        heap.free(self.data);
        heap.free(self.mime);
    }
};
pub const Store = struct {
    // Map keys and values own their allocations. Only access them under mutex.
    // Responses must copy retained bytes into the request arena before unlocking.
    mutex: Io.Mutex = .init,
    slots: Io.Semaphore = .{ .permits = 64 },
    queue_epoch: std.atomic.Value(u32) = .init(0),
    port: u16 = 9000,
    credentials: ?@import("signing.zig").Credentials = null,
    runtime_dir: ?S = null,
    active_runtimes: std.atomic.Value(u32) = .init(0),
    runtime_jobs: Io.Group = .init,
    runners: std.StringHashMapUnmanaged(@import("lambda_runner.zig").Callback) = .empty,
    map: std.StringHashMap(Entry) = std.StringHashMap(Entry).init(heap),
    id: u64 = 0,
    retained: usize = 0,

    snapshot: ?S = null,
    dirty: bool = false,
    journal: ?Journal = null,

    // Writers retain ownership of the displaced entries until the entire
    // request (including an optional atomic snapshot) has succeeded. No
    // allocation is necessary during rollback, even after a StoreFull error.
    const Change = union(enum) {
        inserted: S,
        replaced: struct { key: S, old: Entry },
        removed: struct { key: S, old: Entry },
    };
    const Journal = struct {
        arena: A,
        retained: usize,
        dirty: bool,
        changes: std.ArrayList(Change) = .empty,
    };
    pub fn begin(self: *Store, a: A) void {
        std.debug.assert(self.journal == null);
        self.journal = .{ .arena = a, .retained = self.retained, .dirty = self.dirty };
    }
    pub fn finish(self: *Store, commit: bool) void {
        const log = self.journal orelse return;
        self.journal = null;
        if (commit) {
            for (log.changes.items) |change| switch (change) {
                .inserted => {},
                .replaced => |r| r.old.free(),
                .removed => |r| {
                    heap.free(r.key);
                    r.old.free();
                },
            };
            return;
        }
        var i = log.changes.items.len;
        while (i > 0) {
            i -= 1;
            switch (log.changes.items[i]) {
                .inserted => |key| {
                    const kv = self.map.fetchRemove(key).?;
                    heap.free(kv.key);
                    kv.value.free();
                },
                .replaced => |r| {
                    const entry = self.map.getPtr(r.key).?;
                    entry.free();
                    entry.* = r.old;
                },
                .removed => |r| self.map.putAssumeCapacityNoClobber(r.key, r.old),
            }
        }
        self.retained = log.retained;
        self.dirty = log.dirty;
    }
    fn reserveChange(self: *Store) !void {
        if (self.journal) |*log| try log.changes.ensureUnusedCapacity(log.arena, 1);
    }

    /// A wait must start before any mutation. Callers may only carry
    /// arena-owned values across a pause. Recheck shared state on return.
    pub const Pause = struct {
        store: *Store,
        io: Io,
        arena: A,
        pub fn relock(self: Pause) void {
            self.store.mutex.lockUncancelable(self.io);
            self.store.begin(self.arena);
        }
    };
    pub fn pause(self: *Store, io: Io) !Pause {
        const log = self.journal orelse return error.NoTransaction;
        if (log.changes.items.len != 0) return error.PendingChanges;
        self.journal = null;
        self.mutex.unlock(io);
        return .{ .store = self, .io = io, .arena = log.arena };
    }
    pub fn wait(self: *Store, io: Io, duration: Io.Duration) !void {
        const paused = try self.pause(io);
        defer paused.relock();
        try io.sleep(duration, .awake);
    }
    pub fn persistent(k: S) bool {
        return starts(k, "ddb/") or starts(k, "ddb_tags/") or starts(k, "schema/") or starts(k, "item/") or starts(k, "bus/") or starts(k, "rule/");
    }
    pub fn restore(self: *Store, io: Io) !void {
        const path = self.snapshot orelse return;
        var arena = std.heap.ArenaAllocator.init(heap);
        defer arena.deinit();
        const a = arena.allocator();
        const bytes = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(128 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        const doc = try parse(a, bytes);
        if (doc != .object) return error.InvalidSnapshot;
        var it = doc.object.iterator();
        while (it.next()) |e| {
            const k = e.key_ptr.*;
            if (!persistent(k) or e.value_ptr.* != .string) return error.InvalidSnapshot;
            const data = e.value_ptr.string;
            const val = try parse(a, data);
            if (starts(k, "ddb/")) {
                const names = if (val == .array) val.array.items else try array(val, "names");
                if (names.len != 2 or names[0] != .string or names[1] != .string) return error.InvalidSnapshot;
            } else if (val != .object) return error.InvalidSnapshot;
            try self.save(k, data);
        }
        self.dirty = false;
    }
    pub fn flush(self: *Store, io: Io, a: A) !void {
        const path = self.snapshot orelse return;
        if (!self.dirty) return;
        var doc = V{ .object = .empty };
        var it = self.map.iterator();
        while (it.next()) |e| if (persistent(e.key_ptr.*)) {
            try doc.object.put(a, e.key_ptr.*, .{ .string = e.value_ptr.data });
        };
        const bytes = try encode(a, doc);
        if (bytes.len >= 128 * 1024 * 1024) return error.SnapshotTooLarge;
        var af = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
        defer af.deinit(io);
        try af.file.writeStreamingAll(io, bytes);
        try af.replace(io);
        self.dirty = false;
    }
    pub fn deinit(self: *Store) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            heap.free(e.key_ptr.*);
            e.value_ptr.free();
        }
        self.map.deinit();
    }
    pub fn put(self: *Store, k: S, d: S, mime: S) !void {
        const existing = self.map.get(k);
        const prior = if (existing) |old| k.len + old.data.len + old.mime.len else 0;
        const total = self.retained - prior + k.len + d.len + mime.len;
        if (total > 512 * 1024 * 1024 or (existing == null and self.map.count() >= 100000)) return error.StoreFull;
        const data = try heap.dupe(u8, d);
        errdefer heap.free(data);
        const typ = try heap.dupe(u8, mime);
        errdefer heap.free(typ);
        const key = try heap.dupe(u8, k);
        errdefer heap.free(key);
        var hash: [16]u8 = undefined;
        if (starts(k, "s3/") or starts(k, "part/")) std.crypto.hash.Md5.hash(d, &hash, .{}) else hash = @splat(0);
        try self.reserveChange();
        const r = try self.map.getOrPut(key);
        if (r.found_existing) {
            heap.free(key);
            if (self.journal) |*log| log.changes.appendAssumeCapacity(.{ .replaced = .{ .key = r.key_ptr.*, .old = r.value_ptr.* } }) else r.value_ptr.free();
        } else if (self.journal) |*log| log.changes.appendAssumeCapacity(.{ .inserted = key });
        if (self.snapshot != null and persistent(k)) self.dirty = true;
        self.retained = total;
        r.value_ptr.* = .{ .data = data, .mime = typ };
        r.value_ptr.setTag(&("\"".* ++ std.fmt.bytesToHex(hash, .lower) ++ "\"".*)) catch unreachable;
    }
    pub fn save(self: *Store, k: S, d: S) !void {
        try self.put(k, d, "");
    }
    pub fn get(self: *Store, k: S) ?S {
        return (self.map.get(k) orelse return null).data;
    }
    pub fn remove(self: *Store, k: S) !void {
        try self.reserveChange();
        if (self.map.fetchRemove(k)) |old| {
            if (self.snapshot != null and persistent(k)) self.dirty = true;
            self.retained -= old.key.len + old.value.data.len + old.value.mime.len;
            if (self.journal) |*log| log.changes.appendAssumeCapacity(.{ .removed = .{ .key = old.key, .old = old.value } }) else {
                heap.free(old.key);
                old.value.free();
            }
        }
    }
    pub fn keys(self: *Store, a: A, p: S) ![]S {
        var names: std.ArrayList(S) = .empty;
        var it = self.map.keyIterator();
        while (it.next()) |k| if (starts(k.*, p)) {
            try names.append(a, k.*);
        };
        std.mem.sort(S, names.items, {}, less);
        return names.items;
    }
    pub fn less(_: void, x: S, y: S) bool {
        return std.mem.lessThan(u8, x, y);
    }
};
pub fn eq(x: S, y: S) bool {
    return std.mem.eql(u8, x, y);
}
pub fn starts(x: S, y: S) bool {
    return std.mem.startsWith(u8, x, y);
}
pub fn join(a: A, parts: []const S) !S {
    return std.mem.join(a, "/", parts);
}
pub fn decode(a: A, s: S, form: bool) !S {
    const b = try a.dupe(u8, s);
    if (form) for (b) |*c| {
        if (c.* == '+') c.* = ' ';
    };
    return std.Uri.percentDecodeInPlace(b);
}
pub fn param(a: A, q: S, name: S) !S {
    var it = std.mem.splitScalar(u8, q, '&');
    while (it.next()) |s| {
        var pair = std.mem.splitScalar(u8, s, '=');
        if (eq(pair.first(), name)) return decode(a, pair.rest(), true);
    }
    return "";
}
pub fn xml(a: A, s: S) !S {
    var out = s;
    inline for (.{ .{ "&", "&amp;" }, .{ "<", "&lt;" }, .{ ">", "&gt;" } }) |p| if (std.mem.find(u8, out, p[0]) != null) {
        out = try std.mem.replaceOwned(u8, a, out, p[0], p[1]);
    };
    return out;
}
pub fn failure(a: A, status: std.http.Status, code: S) !Response {
    return .{ .status = status, .body = try fmt(a, "<Error><Code>{s}</Code></Error>", .{code}) };
}
pub fn has(q: S, name: S) bool {
    var it = std.mem.splitScalar(u8, q, '&');
    while (it.next()) |p| {
        var pair = std.mem.splitScalar(u8, p, '=');
        if (eq(pair.first(), name)) return true;
    }
    return false;
}
pub fn parse(a: A, s: S) !V {
    // Bound recursion when re-serializing dynamically typed JSON.
    var depth: usize = 0;
    var quoted = false;
    var escape = false;
    for (s) |c| {
        if (escape) {
            escape = false;
            continue;
        }
        if (quoted and c == '\\') {
            escape = true;
            continue;
        }
        if (c == '"') quoted = !quoted;
        if (quoted) continue;
        if (c == '[' or c == '{') depth += 1;
        if (depth > 64) return error.Invalid;
        if (c == ']' or c == '}') depth -|= 1;
    }
    return std.json.parseFromSliceLeaky(V, a, s, .{});
}
pub fn encode(a: A, v: anytype) !S {
    return std.json.Stringify.valueAlloc(a, v, .{});
}
pub fn field(v: V, name: S) !V {
    if (v != .object) return error.Invalid;
    return v.object.get(name) orelse error.Invalid;
}
pub fn str(v: V, name: S) !S {
    const x = try field(v, name);
    if (x != .string or x.string.len == 0) return error.Invalid;
    return x.string;
}
pub fn nameOf(v: V, name: S) !S {
    const s = try str(v, name);
    if (std.mem.findScalar(u8, s, '/') != null) return error.Invalid;
    return s;
}
pub fn array(v: V, name: S) ![]V {
    const x = try field(v, name);
    if (x != .array) return error.Invalid;
    return x.array.items;
}
pub fn json(a: A, value: anytype) !Response {
    return .{ .body = try encode(a, value), .mime = "application/x-amz-json-1.0" };
}
pub fn jerr(a: A, code: S) !Response {
    var res = try json(a, .{ .__type = code, .message = code });
    res.status = .bad_request;
    return res;
}
pub fn missing(a: A) !Response {
    return jerr(a, "ResourceNotFoundException");
}
pub fn unknown(a: A) !Response {
    return jerr(a, "UnknownOperationException");
}
pub fn empty() Response {
    return .{ .body = "{}", .mime = "application/x-amz-json-1.0" };
}
pub fn next(db: *Store, a: A) !S {
    db.id = try std.math.add(u64, db.id, 1);
    return fmt(a, "{d:0>20}", .{db.id});
}
pub fn suffix(s: S, sep: u8) S {
    return if (std.mem.findScalarLast(u8, s, sep)) |i| s[i + 1 ..] else s;
}
pub fn list(db: *Store, a: A, prefix: S) ![]V {
    const keys = try db.keys(a, prefix);
    const result = try a.alloc(V, keys.len);
    for (keys, result) |k, *v| v.* = try parse(a, db.get(k).?);
    return result;
}
pub fn number(v: V, name: S, min: i64, max: i64) !usize {
    const x = try field(v, name);
    if (x != .integer or x.integer < min or x.integer > max) return error.Invalid;
    return @intCast(x.integer);
}
pub fn optionalNumber(v: V, name: S, default: usize, max: i64) !usize {
    if (v == .object and !v.object.contains(name)) return default;
    return number(v, name, 1, max);
}
pub fn removePrefix(db: *Store, a: A, prefix: S) !void {
    for (try db.keys(a, prefix)) |k| try db.remove(k);
}

pub const json10 = "application/x-amz-json-1.0";
pub const json11 = "application/x-amz-json-1.1";

pub fn fault(a: A, code: S, message: S) !Response {
    var res = try json(a, .{ .__type = code, .message = message });
    res.status = .bad_request;
    return res;
}

pub fn uuid(a: A, io: Io) !S {
    var raw: [16]u8 = undefined;
    io.random(&raw);
    raw[6] = (raw[6] & 0x0f) | 0x40;
    raw[8] = (raw[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(raw, .lower);
    return fmt(a, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..] });
}

pub fn base64(a: A, bytes: S) !S {
    const enc = std.base64.standard.Encoder;
    return enc.encode(try a.alloc(u8, enc.calcSize(bytes.len)), bytes);
}
pub fn unbase64(a: A, value: S) !S {
    const dec = std.base64.standard.Decoder;
    const bytes = try a.alloc(u8, try dec.calcSizeForSlice(value));
    try dec.decode(bytes, value);
    return bytes;
}
pub fn get(v: V, key: S) V {
    return field(v, key) catch .null;
}
pub fn text(v: V, key: S) S {
    return str(v, key) catch "";
}
pub fn boolean(v: V, key: S) bool {
    const value = get(v, key);
    return value == .bool and value.bool;
}
pub fn asFloat(val: V) !f64 {
    const x: f64 = switch (val) {
        .float => val.float,
        .integer => @floatFromInt(val.integer),
        else => return error.Invalid,
    };
    if (!std.math.isFinite(x)) return error.Invalid;
    return x;
}
pub fn from(a: A, value: anytype) !V {
    return parse(a, try encode(a, value));
}
pub fn object() V {
    return .{ .object = .empty };
}
pub fn string(s: S) V {
    return .{ .string = s };
}
pub fn toJson(a: A, value: anytype) !Response {
    return .{ .body = try std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false }), .mime = json10 };
}

test "journal rolls back inserts, overwrites and deletes in reverse order" {
    var db = Store{};
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try db.save("keep", "original");
    const used = db.retained;
    for ([_]bool{ false, true }) |commit| {
        db.begin(a);
        try db.save("keep", "new");
        try db.remove("keep");
        try db.save("keep", "final");
        for (0..200) |i| try db.save(try fmt(a, "item/{d}", .{i}), "data");
        try db.remove("item/17");
        try db.save("item/18", "overwrite");
        db.finish(commit);
        if (!commit) {
            try std.testing.expectEqual(used, db.retained);
            try std.testing.expectEqualStrings("original", db.get("keep").?);
            try std.testing.expectEqual(1, db.map.count());
        } else {
            try std.testing.expectEqualStrings("final", db.get("keep").?);
            try std.testing.expectEqual(200, db.map.count());
        }
    }
}

/// Accept standard and URL-safe tokens, with or without padding.
pub fn decodeToken(a: A, token: S) !S {
    if (token.len > 8192) return error.Invalid;
    const raw = try a.dupe(u8, token);
    for (raw) |*ch| switch (ch.*) {
        '-' => ch.* = '+',
        '_' => ch.* = '/',
        else => {},
    };
    if (std.mem.endsWith(u8, raw, "=")) return unbase64(a, raw);
    const dec = std.base64.standard_no_pad.Decoder;
    const bytes = try a.alloc(u8, try dec.calcSizeForSlice(raw));
    try dec.decode(bytes, raw);
    return bytes;
}
