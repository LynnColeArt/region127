// Streaming HTTP transfer framing. Reject oversized chunks before allocating
// or adding their lengths. AWS payload encoding is handled separately by S3.
const std = @import("std");
const c = @import("core.zig");
const Reader = std.Io.Reader;

pub const max_body = 16 * 1024 * 1024;

pub fn header(line: c.S) !std.http.Header {
    const split = std.mem.findScalar(u8, line, ':') orelse return error.InvalidHeader;
    if (split == 0) return error.InvalidHeader;
    for (line[0..split]) |ch| switch (ch) {
        'A'...'Z', 'a'...'z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', 0x60, '|', '~' => {},
        else => return error.InvalidHeader,
    };
    const value = std.mem.trim(u8, line[split + 1 ..], " \t");
    for (value) |ch| if ((ch < ' ' and ch != '\t') or ch == 127) return error.InvalidHeader;
    return .{ .name = line[0..split], .value = value };
}

fn readLine(in: *Reader) !c.S {
    const line = try in.takeDelimiterInclusive('\n');
    if (!std.mem.endsWith(u8, line, "\r\n")) return error.InvalidChunk;
    return line[0 .. line.len - 2];
}

pub fn readChunked(in: *Reader, a: c.A) !c.S {
    var out: std.ArrayList(u8) = .empty;
    while (true) {
        const raw = try readLine(in);
        var parts = std.mem.splitScalar(u8, raw, ';');
        const hex = parts.first();
        if (hex.len == 0) return error.InvalidChunk;
        for (hex) |ch| if (!std.ascii.isHex(ch)) return error.InvalidChunk;
        const n = std.fmt.parseInt(usize, hex, 16) catch return error.TooLarge;
        if (n == 0) break;
        if (n > max_body - out.items.len) return error.TooLarge;
        try in.appendExact(a, &out, n);
        if (!c.eq(try in.take(2), "\r\n")) return error.InvalidChunk;
    }
    var left: usize = 16384;
    while (true) {
        const trailer = try readLine(in);
        if (trailer.len == 0) return out.items;
        if (trailer.len + 2 > left) return error.InvalidHeader;
        left -= trailer.len + 2;
        const field = try header(trailer);
        inline for (.{ "content-length", "transfer-encoding", "host" }) |name| {
            if (std.ascii.eqlIgnoreCase(field.name, name)) return error.InvalidHeader;
        }
    }
}
