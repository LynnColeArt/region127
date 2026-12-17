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
    pub fn authority(self: Request, a: A, port: u16) !S {
        const host = self.header("host");
        return if (host.len > 0) host else fmt(a, "127.0.0.1:{d}", .{port});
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
    /// A retained object body that is already open. The handler opens the
    /// blob while the store lock is held, so an overwrite or delete cannot
    /// remove the bytes before the response is written. The caller closes it.
    file: ?FileBody = null,

    pub fn add(self: *Response, a: A, name: S, value: S) !void {
        if (name.len == 0 or std.mem.findAny(u8, name, "\r\n: ") != null or std.mem.findAny(u8, value, "\r\n") != null) return error.InvalidHeader;
        try self.headers.append(a, .{ .name = name, .value = value });
    }
};
pub const FileBody = struct {
    file: Io.File,
    offset: usize = 0,
    len: usize,
};
pub const Entry = struct {
    data: S,
    mime: S,
    // The vector index owns typed coordinates alongside the metadata. The
    // same journal and byte budget cover both parts of an update.
    coordinates: []const f32 = &.{},
    // Large retained values can live in a file-backed read-only mapping
    // instead of the retained heap. `data` points at the mapping when `map`
    // is set.
    map: ?Io.File.MemoryMap = null,
    blob: ?S = null,
    size: usize = 0,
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
    fn bytes(self: Entry) usize {
        // File-backed bytes are not part of the retained heap. Keep the path
        // and metadata in the budget so the map itself still has a ceiling.
        const stored = if (self.map == null) self.data.len else 0;
        return stored + self.mime.len + self.coordinates.len * @sizeOf(f32) + (if (self.blob) |p| p.len else 0);
    }
};
pub const Store = struct {
    // Map keys and values own their allocations. Only access them under mutex.
    // Responses must copy retained bytes into the request arena before unlocking.
    mutex: Io.RwLock = .init,
    // Once published, only exclusive requests may mutate the store.
    // Initialization and snapshot restore run before publication.
    live: bool = false,
    queue_epoch: std.atomic.Value(u32) = .init(0),
    port: u16 = 9000,
    s3_region: S = "us-east-1",
    sqs_region: S = "us-east-1",
    credentials: ?@import("signing.zig").Credentials = null,
    runtime_dir: ?S = null,
    // Retained-store limits. A null limit is unlimited; tests and embedders
    // can opt out of the default ceiling without changing the data model.
    max_retained_bytes: ?usize = 512 * 1024 * 1024,
    max_entries: ?usize = 100_000,
    max_body_bytes: usize = 16 * 1024 * 1024,
    max_multipart_bytes: usize = 64 * 1024 * 1024,
    // Optional disk backing for large S3 object and part bodies.
    io: Io = undefined,
    blob_dir: ?S = null,
    blob_threshold: usize = 1024 * 1024,
    blob_seq: u64 = 0,
    // Durable S3 body files. Unlike blob_dir, these survive shutdown and are
    // indexed in the snapshot so the objects can be reopened on startup.
    s3_dir: ?S = null,
    // In-memory guard for the one-per-minute schedule scan. Never persisted.
    tick_minute: i64 = -1,
    active_runtimes: std.atomic.Value(u32) = .init(0),
    runtime_jobs: Io.Group = .init,
    runners: std.StringHashMapUnmanaged(@import("lambda_runner.zig").Callback) = .empty,
    map: std.StringHashMap(Entry) = std.StringHashMap(Entry).init(heap),
    id: u64 = 0,
    retained: usize = 0,

    snapshot: ?S = null,
    dirty: bool = false,
    journal: ?Journal = null,

    // Keep an existing v1 store writable under its original filename. Both
    // the server and the offline importer must agree on a single destination.
    pub fn snapshotPath(a: A, io: Io, dir: S) !S {
        const current = "region127-v1.json";
        const legacy = "flocizig-v1.json";
        const folder = try Io.Dir.cwd().openDir(io, dir, .{});
        defer folder.close(io);
        folder.access(io, legacy, .{}) catch |err| switch (err) {
            error.FileNotFound => return join(a, &.{ dir, current }),
            else => return err,
        };
        folder.access(io, current, .{}) catch |err| switch (err) {
            error.FileNotFound => return join(a, &.{ dir, legacy }),
            else => return err,
        };
        return error.AmbiguousSnapshots;
    }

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
                .replaced => |r| self.freeEntry(r.old),
                .removed => |r| {
                    self.map.allocator.free(r.key);
                    self.freeEntry(r.old);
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
                    self.map.allocator.free(kv.key);
                    self.freeEntry(kv.value);
                },
                .replaced => |r| {
                    const entry = self.map.getPtr(r.key).?;
                    self.freeEntry(entry.*);
                    entry.* = r.old;
                },
                .removed => |r| self.map.putAssumeCapacityNoClobber(r.key, r.old),
            }
        }
        self.retained = log.retained;
        self.dirty = log.dirty;
    }
    fn requireWriter(self: *Store) !void {
        if (self.live and self.journal == null) return error.ReadOnly;
    }
    fn reserveChange(self: *Store) !void {
        try self.requireWriter();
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
        return starts(k, "ddb/") or starts(k, "ddb_tags/") or starts(k, "schema/") or starts(k, "item/") or
            starts(k, "bus/") or starts(k, "rule/") or starts(k, "targets/") or starts(k, "schedule/") or
            starts(k, "bucket/") or starts(k, "s3index/") or starts(k, "meta/") or starts(k, "tags/") or
            starts(k, "versioning/") or starts(k, "upload/");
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
        var record = std.heap.ArenaAllocator.init(heap);
        defer record.deinit();
        const scratch = record.allocator();
        var it = doc.object.iterator();
        while (it.next()) |e| {
            defer _ = record.reset(.{ .retain_with_limit = 65536 });
            const k = e.key_ptr.*;
            if (!persistent(k) or e.value_ptr.* != .string) return error.InvalidSnapshot;
            const data = e.value_ptr.string;
            if (starts(k, "bucket/") or starts(k, "versioning/") or starts(k, "upload/") or starts(k, "tags/")) {
                try self.save(k, data);
                continue;
            }
            const val = try parse(scratch, data);
            if (starts(k, "targets/")) {
                if (val != .array) return error.InvalidSnapshot;
                try self.save(k, data);
                continue;
            }
            if (starts(k, "schedule/")) {
                const state = std.json.parseFromSliceLeaky(@import("scheduler.zig").ScheduleState, scratch, data, .{}) catch return error.InvalidSnapshot;
                if (state.anchor < 0 or state.last < 0) return error.InvalidSnapshot;
                try self.save(k, data);
                continue;
            }
            if (starts(k, "ddb/")) {
                const names = if (val == .array) val.array.items else try array(val, "names");
                if (names.len != 2 or names[0] != .string or names[1] != .string or names[0].string.len == 0 or
                    eq(names[0].string, names[1].string)) return error.InvalidSnapshot;
                if (val == .object) {
                    _ = try std.json.parseFromSliceLeaky(@import("ddb_table.zig").Keys, scratch, data, .{});
                }
            } else if (val != .object) return error.InvalidSnapshot;
            if (starts(k, "item/")) try @import("ddb_value.zig").validateItem(scratch, val);
            if (starts(k, "ddb_tags/")) {
                for (val.object.values()) |v| if (v != .string) return error.InvalidSnapshot;
            }
            try self.save(k, data);
        }
        self.dirty = false;
    }
    pub fn flush(self: *Store, io: Io) !void {
        const path = self.snapshot orelse return;
        if (!self.dirty) return;
        try self.writeSnapshot(io, path, true);
        self.dirty = false;
    }
    pub fn publishNew(self: *Store, io: Io, path: S) !void {
        try self.writeSnapshot(io, path, false);
    }
    fn writeSnapshot(self: *Store, io: Io, path: S, comptime replace: bool) !void {
        // The atomic file is the scratch space. Avoid a second in-memory
        // map and a complete encoded copy of the snapshot on every write.
        var af = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = replace });
        defer af.deinit(io);
        var buf: [16384]u8 = undefined;
        var file = af.file.writer(io, &buf);
        var json_writer: std.json.Stringify = .{ .writer = &file.interface };
        try json_writer.beginObject();
        var it = self.map.iterator();
        while (it.next()) |e| if (persistent(e.key_ptr.*)) {
            try json_writer.objectField(e.key_ptr.*);
            try json_writer.write(e.value_ptr.data);
            if (file.logicalPos() >= 128 * 1024 * 1024 - 1) return error.SnapshotTooLarge;
        };
        try json_writer.endObject();
        try file.flush();
        if (replace) try af.replace(io) else try af.link(io);
    }
    pub fn deinit(self: *Store) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.map.allocator.free(e.key_ptr.*);
            self.deinitEntry(e.value_ptr.*);
        }
        self.map.deinit();
    }
    fn durableBlob(self: *const Store, path: S) bool {
        const dir = self.s3_dir orelse return false;
        return starts(path, dir) and (path.len == dir.len or path[dir.len] == '/');
    }
    fn freeEntry(self: *Store, entry: Entry) void {
        if (entry.map) |mapped| {
            var mm = mapped;
            mm.destroy(self.io);
        }
        if (entry.blob) |path| {
            Io.Dir.cwd().deleteFile(self.io, path) catch {};
            self.map.allocator.free(path);
        }
        if (entry.map == null) self.map.allocator.free(entry.data);
        self.map.allocator.free(entry.mime);
        self.map.allocator.free(entry.coordinates);
    }
    fn deinitEntry(self: *Store, entry: Entry) void {
        if (entry.map) |mapped| {
            var mm = mapped;
            mm.destroy(self.io);
        }
        if (entry.blob) |path| {
            if (!self.durableBlob(path)) Io.Dir.cwd().deleteFile(self.io, path) catch {};
            self.map.allocator.free(path);
        }
        if (entry.map == null) self.map.allocator.free(entry.data);
        self.map.allocator.free(entry.mime);
        self.map.allocator.free(entry.coordinates);
    }
    fn limited(limit: ?usize, value: usize) bool {
        return if (limit) |maximum| value > maximum else false;
    }
    fn spillable(self: *const Store, len: usize) bool {
        return self.blob_dir != null and len >= self.blob_threshold;
    }
    const Blob = struct { path: S, map: Io.File.MemoryMap };
    fn spillBlob(self: *Store, bytes: S) !Blob {
        const owner = self.map.allocator;
        const seq = self.blob_seq;
        self.blob_seq += 1;
        const path = try fmt(owner, "{s}/{d}", .{ self.blob_dir.?, seq });
        errdefer owner.free(path);
        var file = try Io.Dir.cwd().createFile(self.io, path, .{ .read = true });
        var closed = false;
        defer if (!closed) file.close(self.io);
        try file.writePositionalAll(self.io, bytes, 0);
        var mapped = try Io.File.MemoryMap.create(self.io, file, .{
            .len = bytes.len,
            .protection = .{ .read = true, .write = false },
            .populate = false,
        });
        errdefer mapped.destroy(self.io);
        file.close(self.io);
        closed = true;
        return .{ .path = path, .map = mapped };
    }
    /// Write a durable small body. The body stays in the retained heap; the
    /// file only carries it across a restart, and is removed with the entry.
    fn writeDurableFile(self: *Store, bytes: S) !S {
        const owner = self.map.allocator;
        const name = try uuid(owner, self.io);
        defer owner.free(name);
        const path = try fmt(owner, "{s}/{s}", .{ self.s3_dir.?, name });
        errdefer owner.free(path);
        var file = try Io.Dir.cwd().createFile(self.io, path, .{ .read = true });
        defer file.close(self.io);
        try file.writePositionalAll(self.io, bytes, 0);
        return path;
    }
    fn writeDurableBlob(self: *Store, bytes: S) !Blob {
        const owner = self.map.allocator;
        const name = try uuid(owner, self.io);
        defer owner.free(name);
        const path = try fmt(owner, "{s}/{s}", .{ self.s3_dir.?, name });
        errdefer owner.free(path);
        var file = try Io.Dir.cwd().createFile(self.io, path, .{ .read = true });
        var closed = false;
        defer if (!closed) file.close(self.io);
        try file.writePositionalAll(self.io, bytes, 0);
        var mapped = try Io.File.MemoryMap.create(self.io, file, .{
            .len = bytes.len,
            .protection = .{ .read = true, .write = false },
            .populate = false,
        });
        errdefer mapped.destroy(self.io);
        file.close(self.io);
        closed = true;
        return .{ .path = path, .map = mapped };
    }
    pub fn put(self: *Store, k: S, d: S, mime: S) !void {
        try self.storeEntry(k, d, mime, &.{});
    }
    pub fn saveVector(self: *Store, k: S, metadata: S, values: []const f32) !void {
        try checkShape(metadata);
        try self.storeEntry(k, metadata, "", values);
    }
    fn storeEntry(self: *Store, k: S, d: S, mime: S, values: []const f32) !void {
        const existing = self.map.getEntry(k);
        const prior = if (existing) |old| k.len + old.value_ptr.bytes() else 0;
        const base = self.retained - prior + k.len + mime.len + values.len * @sizeOf(f32);
        const durable_s3 = self.s3_dir != null and (starts(k, "s3/") or starts(k, "part/"));
        // Empty bodies stay inline: mapping a file of zero length fails, and
        // the restore path records them with an empty blob name instead.
        // Large bodies map read-only and leave the ceiling. Small ones are
        // written through to s3-objects for durability but stay in the
        // retained heap, so churn reuses recycled allocator buckets instead
        // of paging in fresh mappings per request.
        const durable_large = durable_s3 and d.len >= self.blob_threshold;
        const durable_small = durable_s3 and d.len > 0 and d.len < self.blob_threshold;
        const spill = durable_large or self.spillable(d.len);
        if ((!spill and limited(self.max_retained_bytes, base + d.len)) or
            (existing == null and if (self.max_entries) |maximum| self.map.count() >= maximum else false)) return error.StoreFull;
        try self.reserveChange();
        const owner = self.map.allocator;
        var blob: ?Blob = if (durable_large) try self.writeDurableBlob(d) else if (spill) try self.spillBlob(d) else null;
        errdefer if (blob) |b| {
            var mapped = b.map;
            mapped.destroy(self.io);
            Io.Dir.cwd().deleteFile(self.io, b.path) catch {};
            owner.free(b.path);
        };
        var durable_path: ?S = null;
        if (durable_small) {
            durable_path = try self.writeDurableFile(d);
            errdefer if (durable_path) |p| {
                Io.Dir.cwd().deleteFile(self.io, p) catch {};
                owner.free(p);
            };
        }
        const total = base + (if (blob) |b| b.path.len else d.len + (if (durable_path) |p| p.len else 0));
        if (limited(self.max_retained_bytes, total)) return error.StoreFull;
        const data = if (blob) |b| b.map.memory else try owner.dupe(u8, d);
        errdefer if (blob == null) owner.free(data);
        const typ = try owner.dupe(u8, mime);
        errdefer owner.free(typ);
        const coords = try owner.dupe(f32, values);
        errdefer owner.free(coords);
        var entry = Entry{
            .data = data,
            .mime = typ,
            .coordinates = coords,
            .map = if (blob) |b| b.map else null,
            .blob = if (blob) |b| b.path else durable_path,
            .size = d.len,
        };
        if (starts(k, "s3/") or starts(k, "part/")) {
            var hash: [16]u8 = undefined;
            std.crypto.hash.Md5.hash(d, &hash, .{});
            try entry.setTag(&("\"".* ++ std.fmt.bytesToHex(hash, .lower) ++ "\"".*));
        }
        // k may point inside a displaced value. Finish inspecting it before
        // releasing the previous entry, and reuse the map's existing key.
        const durable = self.snapshot != null and persistent(k);
        if (existing) |old| {
            if (self.journal) |*log| {
                log.changes.appendAssumeCapacity(.{ .replaced = .{ .key = old.key_ptr.*, .old = old.value_ptr.* } });
            } else self.freeEntry(old.value_ptr.*);
            old.value_ptr.* = entry;
        } else {
            const key = try owner.dupe(u8, k);
            errdefer owner.free(key);
            try self.map.putNoClobber(key, entry);
            if (self.journal) |*log| log.changes.appendAssumeCapacity(.{ .inserted = key });
        }
        blob = null;
        if (durable) self.dirty = true;
        self.retained = total;
    }
    // Use this when nesting or merging user documents. A successful write
    // must stay within the same shape limits the read path enforces.
    pub fn saveDocument(self: *Store, k: S, d: S) !void {
        try checkShape(d);
        try self.save(k, d);
    }
    pub fn save(self: *Store, k: S, d: S) !void {
        try self.put(k, d, "");
    }
    pub fn get(self: *Store, k: S) ?S {
        return (self.map.get(k) orelse return null).data;
    }
    pub fn openBlob(self: *Store, path: S) !Io.File {
        return Io.Dir.cwd().openFile(self.io, path, .{});
    }
    fn s3IndexKey(a: A, id: S) !S {
        const encoded = try a.alloc(u8, id.len * 2);
        defer a.free(encoded);
        const chars = "0123456789abcdef";
        for (id, 0..) |b, i| {
            encoded[i * 2] = chars[b >> 4];
            encoded[i * 2 + 1] = chars[b & 15];
        }
        return std.mem.concat(a, u8, &.{ "s3index/", encoded });
    }
    /// Persist the small object index entry after the S3 handler has set the
    /// object's modified time. The body itself remains in a durable file;
    /// empty bodies are stored inline and indexed with an empty blob name.
    pub fn saveS3Index(self: *Store, a: A, id: S) !void {
        if (self.s3_dir == null or !(starts(id, "s3/") or starts(id, "part/"))) return;
        const entry = self.map.get(id) orelse return;
        const name = if (entry.blob) |path| std.fs.path.basename(path) else "";
        const index = .{ .id = id, .size = entry.size, .mime = entry.mime, .etag = entry.etag(), .modified = entry.modified_ms, .blob = name };
        try self.saveDocument(try s3IndexKey(a, id), try encode(a, index));
    }
    fn removeS3Index(self: *Store, id: S) anyerror!void {
        if (self.s3_dir == null or !(starts(id, "s3/") or starts(id, "part/"))) return;
        const owner = self.map.allocator;
        const key = try s3IndexKey(owner, id);
        defer owner.free(key);
        try self.remove(key);
    }
    pub fn remove(self: *Store, k: S) anyerror!void {
        try self.removeS3Index(k);
        try self.reserveChange();
        if (self.map.fetchRemove(k)) |old| {
            if (self.snapshot != null and persistent(k)) self.dirty = true;
            self.retained -= old.key.len + old.value.bytes();
            if (self.journal) |*log| log.changes.appendAssumeCapacity(.{ .removed = .{ .key = old.key, .old = old.value } }) else {
                self.map.allocator.free(old.key);
                self.freeEntry(old.value);
            }
        }
    }
    const S3Index = struct { id: S, size: usize, mime: S, etag: S, modified: i64, blob: S };
    fn adoptS3Blob(self: *Store, a: A, index: S3Index) !void {
        if (std.mem.findScalar(u8, index.blob, '/') != null) return error.InvalidSnapshot;
        var entry = Entry{ .data = &.{}, .mime = try self.map.allocator.dupe(u8, index.mime), .size = index.size };
        errdefer self.map.allocator.free(entry.mime);
        if (index.blob.len == 0) {
            // Empty bodies have no file. Their bytes stay in the heap.
            if (index.size != 0) return error.InvalidSnapshot;
            entry.data = try self.map.allocator.dupe(u8, &.{});
            entry.coordinates = &.{};
        } else {
            const path = try fmt(a, "{s}/{s}", .{ self.s3_dir.?, index.blob });
            var file = try Io.Dir.cwd().openFile(self.io, path, .{});
            var closed = false;
            defer if (!closed) file.close(self.io);
            var mapped = try Io.File.MemoryMap.create(self.io, file, .{
                .len = index.size,
                .protection = .{ .read = true, .write = false },
                .populate = false,
            });
            errdefer mapped.destroy(self.io);
            file.close(self.io);
            closed = true;
            const blob = try self.map.allocator.dupe(u8, path);
            errdefer self.map.allocator.free(blob);
            entry.data = mapped.memory;
            entry.coordinates = &.{};
            entry.map = mapped;
            entry.blob = blob;
        }
        entry.modified_ms = index.modified;
        try entry.setTag(index.etag);
        const key = try self.map.allocator.dupe(u8, index.id);
        errdefer self.map.allocator.free(key);
        try self.map.putNoClobber(key, entry);
        self.retained += key.len + entry.bytes();
    }
    pub fn restoreS3(self: *Store, io: Io) !void {
        const dir = self.s3_dir orelse {
            // Volatile S3 (-s3-volatile or no data directory): drop stale
            // index rows left behind by a previous durable run.
            var arena = std.heap.ArenaAllocator.init(heap);
            defer arena.deinit();
            const a = arena.allocator();
            for (try self.keys(a, "s3index/")) |key| try self.remove(key);
            return;
        };
        var arena = std.heap.ArenaAllocator.init(heap);
        defer arena.deinit();
        const a = arena.allocator();
        var referenced = std.StringHashMap(void).init(a);
        for (try self.keys(a, "s3index/")) |key| {
            const raw = self.get(key) orelse continue;
            const index = std.json.parseFromSliceLeaky(S3Index, a, raw, .{ .allocate = .alloc_always }) catch return error.InvalidSnapshot;
            try self.adoptS3Blob(a, index);
            try referenced.put(index.blob, {});
        }
        // Files written just before a crash but never published by a snapshot
        // are removed. A referenced file that is missing fails adoptS3Blob.
        var folder = try Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
        defer folder.close(io);
        var it = folder.iterate();
        while (try it.next(io)) |item| if (item.kind == .file and !referenced.contains(item.name))
            folder.deleteFile(io, item.name) catch {};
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
// Bound recursive re-serialization as well as expansion of dense arrays
// into dynamic JSON nodes. Ignore escapes and punctuation in string values.
fn checkShape(s: S) !void {
    var nodes: usize = 0;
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
        if (c == '[' or c == '{' or c == ',') nodes += 1;
        if (depth > 64 or nodes > 262144) return error.Invalid;
        if (c == ']' or c == '}') depth -|= 1;
    }
}
pub fn parse(a: A, s: S) !V {
    try checkShape(s);
    return std.json.parseFromSliceLeaky(V, a, s, .{ .allocate = .alloc_always });
}
pub fn requestObject(a: A, raw: S) !V {
    const body = std.mem.trim(u8, raw, " \t\r\n");
    if (body.len == 0) return object();
    const v = try parse(a, body);
    if (v != .object) return error.Invalid;
    return v;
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
pub fn empty() Response {
    return .{ .body = "{}", .mime = "application/x-amz-json-1.0" };
}
pub fn next(db: *Store, a: A) !S {
    try db.requireWriter();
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

test "store limits are configurable and may be disabled" {
    var db = Store{ .max_retained_bytes = 8, .max_entries = 1 };
    defer db.deinit();
    try db.save("a", "12345");
    try std.testing.expectError(error.StoreFull, db.save("b", "12345"));
    try std.testing.expectError(error.StoreFull, db.save("a", "123456789"));
    db.max_retained_bytes = null;
    db.max_entries = null;
    try db.save("b", "12345");
    try db.save("a", "123456789");
    try std.testing.expectEqualStrings("123456789", db.get("a").?);
}

test "disk-backed S3 entries leave the retained heap and remove their files" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder = try join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "blobs" });
    try Io.Dir.cwd().createDirPath(t.io, folder);
    var db = Store{ .io = t.io, .blob_dir = folder, .blob_threshold = 1 };
    defer db.deinit();
    const payload = "abcdefghijkl";
    try db.put("s3/bucket/key", payload, "text/plain");
    const entry = db.map.get("s3/bucket/key").?;
    try t.expect(entry.map != null);
    try t.expect(entry.blob != null);
    try t.expect(entry.size == payload.len);
    try t.expect(entry.data.len == payload.len);
    try t.expect(db.retained == "s3/bucket/key".len + "text/plain".len + entry.blob.?.len);
    try t.expectEqualStrings(payload, db.get("s3/bucket/key").?);
    const path = try a.dupe(u8, entry.blob.?);
    try db.remove("s3/bucket/key");
    try t.expectError(error.FileNotFound, Io.Dir.cwd().openFile(t.io, path, .{}));
    try db.save("ddb/large", payload);
    try t.expect(db.map.get("ddb/large").?.map != null);
    try t.expectEqualStrings(payload, db.get("ddb/large").?);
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

fn allocationTrial(owner: A) !void {
    const t = std.testing;
    var db = Store{ .map = .init(owner), .snapshot = "snapshot" };
    defer db.deinit();
    try db.put("ddb/first", "previous", "type");
    db.dirty = false;
    const retained = db.retained;
    var arena = std.heap.ArenaAllocator.init(owner);
    defer arena.deinit();
    db.begin(arena.allocator());
    const changes = struct {
        fn apply(store: *Store) !void {
            try store.put("ddb/first", "replacement", "new-type");
            try store.remove("ddb/first");
            try store.save("ddb/first", "third");
            for (0..13) |i| {
                var buf: [24]u8 = undefined;
                try store.save(try std.fmt.bufPrint(&buf, "item/{d}", .{i}), "data");
            }
            try store.remove("item/3");
            try store.saveVector("vec/demo/one", "{}", &.{ 0, -1, 1 });
            try store.saveVector("vec/demo/one", "{}", &.{ 1, 2, 3 });
            try store.remove("vec/demo/one");
        }
    };
    changes.apply(&db) catch |err| {
        db.finish(false);
        try t.expect(!db.dirty);
        try t.expectEqual(retained, db.retained);
        try t.expectEqual(1, db.map.count());
        try t.expectEqualStrings("previous", db.get("ddb/first").?);
        try t.expectEqualStrings("type", db.map.get("ddb/first").?.mime);
        return err;
    };
    db.finish(true);
    try t.expect(db.dirty);
    try t.expectEqual(13, db.map.count());
    try t.expectEqualStrings("third", db.get("ddb/first").?);
}

test "rollback and release ownership at every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationTrial, .{});
    // Exercise individual allocations under malloc interceptors too, without
    // a slab or a debug allocator between the store and the heap checker.
    if (@import("builtin").link_libc) {
        try std.testing.checkAllAllocationFailures(std.heap.c_allocator, allocationTrial, .{});
    }
}

test "overwriting an entry accepts a key borrowed from its displaced data" {
    var db = Store{ .snapshot = "snapshot" };
    defer db.deinit();
    try db.save("ddb/one", "ddb/one");
    const key = db.get("ddb/one").?;
    db.dirty = false;
    try db.save(key, "new");
    try std.testing.expect(db.dirty);
    try std.testing.expectEqualStrings("new", db.get("ddb/one").?);
}

test "shared readers cannot modify live entries or counters" {
    var db = Store{};
    defer db.deinit();
    try db.save("data", "stable");
    db.live = true;
    try std.testing.expectError(error.ReadOnly, db.save("data", "changed"));
    try std.testing.expectError(error.ReadOnly, db.remove("data"));
    try std.testing.expectError(error.ReadOnly, next(&db, std.testing.allocator));
    try std.testing.expectEqualStrings("stable", db.get("data").?);
    try std.testing.expectEqual(0, db.id);
}
