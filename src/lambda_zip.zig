// Bounded, single-disk ZIP packages for Lambda. Verify both directory and
// local headers, member paths, lengths and CRCs. No names from the archive
// are passed to a shell or used outside the new private invocation directory.
const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const Io = c.Io;
const zip = std.zip;
const flate = std.compress.flate;
const max_code = 64 * 1024 * 1024;
const max_members = 4096;

fn span(raw: S, pos: usize, n: usize) !S {
    if (pos > raw.len or n > raw.len - pos) return error.InvalidZip;
    return raw[pos .. pos + n];
}
fn header(comptime T: type, raw: S, pos: usize, signature: [4]u8) !T {
    const slice = try span(raw, pos, @sizeOf(T));
    var record = std.mem.bytesToValue(T, slice[0..@sizeOf(T)]);
    if (@import("builtin").target.cpu.arch.endian() != .little) std.mem.byteSwapAllFields(T, &record);
    if (!c.eq(&record.signature, &signature)) return error.InvalidZip;
    return record;
}
fn validatePath(name: S) !void {
    if (name.len == 0 or name.len > 1024 or name[0] == '/' or std.mem.findAny(u8, name, "\\:\x00") != null or !std.unicode.utf8ValidateSlice(name)) return error.UnsafePath;
    var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, name, "/"), '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (depth > 32 or part.len == 0 or part.len > 255 or c.eq(part, ".") or c.eq(part, "..")) return error.UnsafePath;
    }
}
const Member = struct {
    name: S,
    compressed: S,
    method: zip.CompressionMethod,
    size: usize,
    crc: u32,
    executable: bool,
    directory: bool,

    fn contents(self: Member, a: A, window: []u8) !S {
        const bytes = if (self.method == .store) self.compressed else blk: {
            var in = Io.Reader.fixed(self.compressed);
            var inflate = flate.Decompress.init(&in, .raw, window);
            const result = try a.alloc(u8, self.size + 1);
            const actual = try inflate.reader.readSliceShort(result);
            if (actual != self.size) return error.InvalidZip;
            break :blk result[0..actual];
        };
        if (bytes.len != self.size or std.hash.Crc32.hash(bytes) != self.crc) return error.InvalidZip;
        return bytes;
    }
    fn write(self: Member, io: Io, dir: Io.Dir, bytes: S) !void {
        if (self.directory) {
            try dir.createDirPath(io, std.mem.trimEnd(u8, self.name, "/"));
            return;
        }
        if (std.fs.path.dirname(self.name)) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = self.name, .data = bytes, .flags = .{ .exclusive = true, .permissions = .fromMode(if (self.executable) 0o700 else 0o600) } });
    }
};

fn directory(a: A, raw: S) ![]Member {
    const end = std.mem.findLast(u8, raw, &zip.end_record_sig) orelse return error.InvalidZip;
    const trailer = try header(zip.EndRecord, raw, end, zip.end_record_sig);
    if (trailer.need_zip64() or trailer.disk_number != 0 or trailer.central_directory_disk_number != 0 or trailer.record_count_disk != trailer.record_count_total or
        trailer.record_count_total > max_members or end + @sizeOf(zip.EndRecord) + trailer.comment_len != raw.len) return error.InvalidZip;
    const start: usize = trailer.central_directory_offset;
    if (start > end or end - start != trailer.central_directory_size) return error.InvalidZip;
    var seen = std.StringHashMap(void).init(a);
    const entries = try a.alloc(Member, trailer.record_count_total);
    var pos = start;
    var total: usize = 0;
    for (entries) |*entry| {
        const central = try header(zip.CentralDirectoryFileHeader, raw[0..end], pos, zip.central_file_header_sig);
        pos += @sizeOf(zip.CentralDirectoryFileHeader);
        const name = try span(raw[0..end], pos, central.filename_len);
        try validatePath(name);
        if ((try seen.getOrPut(std.mem.trimEnd(u8, name, "/"))).found_existing) return error.InvalidZip;
        pos += @as(usize, central.filename_len) + central.extra_len + central.comment_len;
        if (central.disk_number != 0 or central.flags.encrypted or (central.compression_method != .store and central.compression_method != .deflate)) return error.InvalidZip;
        if (central.uncompressed_size > max_code - total) return error.PackageTooLarge;
        total += central.uncompressed_size;
        const offset: usize = central.local_file_header_offset;
        const local = try header(zip.LocalFileHeader, raw[0..start], offset, zip.local_file_header_sig);
        if (local.flags.encrypted or local.compression_method != central.compression_method) return error.InvalidZip;
        const name_offset = offset + @sizeOf(zip.LocalFileHeader);
        if (!c.eq(name, try span(raw[0..start], name_offset, local.filename_len))) return error.InvalidZip;
        const data = try span(raw[0..start], name_offset + local.filename_len + local.extra_len, central.compressed_size);
        const mode = central.external_file_attributes >> 16;
        const file_type = mode & 0o170000;
        const folder = std.mem.endsWith(u8, name, "/");
        if (file_type != 0 and file_type != (if (folder) @as(u32, 0o040000) else 0o100000)) return error.UnsafePath;
        if (folder and central.uncompressed_size != 0) return error.InvalidZip;
        entry.* = .{ .name = name, .compressed = data, .method = central.compression_method, .size = central.uncompressed_size, .crc = central.crc32, .executable = mode & 0o111 != 0, .directory = folder };
    }
    if (pos != end) return error.InvalidZip;
    return entries;
}

/// Passing null checks the same input without creating any files.
pub fn unpack(a: A, io: Io, raw: S, destination: ?Io.Dir) !bool {
    const entries = try directory(a, raw);
    const window = try a.alloc(u8, flate.max_window_len);
    var bootstrap = false;
    for (entries) |entry| {
        var scratch = std.heap.ArenaAllocator.init(c.heap);
        defer scratch.deinit();
        const bytes = try entry.contents(scratch.allocator(), window);
        if (destination) |dir| try entry.write(io, dir, bytes);
        if (c.eq(entry.name, "bootstrap") and !entry.directory) bootstrap = true;
    }
    return bootstrap;
}

test "archive paths cannot escape the invocation directory" {
    try validatePath("lib/value..txt");
    for ([_]S{ "../a", "/root", "a/../b", "x\\y", "x\x00", "dir//file", "./file", "C:/data", "dir/" ** 34 }) |name| try std.testing.expectError(error.UnsafePath, validatePath(name));
    try std.testing.expectError(error.InvalidZip, unpack(std.testing.allocator, std.testing.io, "PK\x05\x06", null));
}
