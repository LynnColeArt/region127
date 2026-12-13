//! UTC timestamps shared by S3, Lambda and EventBridge.
const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const epoch = std.time.epoch;
const months = [_]S{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
const weekdays = [_]S{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
const max_seconds = 253402300799; // last second of year 9999

pub const Style = enum { iso, iso_millis, lambda, http };
pub fn format(a: A, ms: i64, style: Style) !S {
    if (ms < 0 or @divTrunc(ms, 1000) > max_seconds) return error.InvalidTime;
    const t = epoch.EpochSeconds{ .secs = @intCast(@divTrunc(ms, 1000)) };
    const days = t.getEpochDay();
    const date = days.calculateYearDay();
    const md = date.calculateMonthDay();
    const daytime = t.getDaySeconds();
    const hms = try c.fmt(a, "{d:0>2}:{d:0>2}:{d:0>2}", .{ daytime.getHoursIntoDay(), daytime.getMinutesIntoHour(), daytime.getSecondsIntoMinute() });
    const month = @intFromEnum(md.month);
    const day = md.day_index + 1;
    if (style == .http) return c.fmt(a, "{s}, {d:0>2} {s} {d} {s} GMT", .{ weekdays[days.day % 7], day, months[month - 1], date.year, hms });
    const frac = if (style == .iso and @mod(ms, 1000) == 0) "" else try c.fmt(a, ".{d:0>3}", .{@as(u16, @intCast(@mod(ms, 1000)))});
    return c.fmt(a, "{d:0>4}-{d:0>2}-{d:0>2}T{s}{s}{s}", .{ date.year, month, day, hms, frac, if (style == .lambda) "+0000" else "Z" });
}

fn digits(raw: S) !u16 {
    for (raw) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidTime;
    return std.fmt.parseInt(u16, raw, 10);
}
fn leaps(year: i64) i64 {
    const n = year - 1;
    return @divFloor(n, 4) - @divFloor(n, 100) + @divFloor(n, 400);
}
fn toSeconds(year: u16, month: u16, day: u16, hms: S) !i64 {
    if (year < 1970 or year > 9999 or month < 1 or month > 12 or day < 1 or day > epoch.getDaysInMonth(year, @enumFromInt(month))) return error.InvalidTime;
    if (hms.len != 8 or hms[2] != ':' or hms[5] != ':') return error.InvalidTime;
    const h = try digits(hms[0..2]);
    const m = try digits(hms[3..5]);
    const s = try digits(hms[6..8]);
    if (h > 23 or m > 59 or s > 59) return error.InvalidTime;
    var days = (@as(i64, year) - 1970) * 365 + leaps(year) - leaps(1970) + day - 1;
    for (1..month) |i| days += epoch.getDaysInMonth(year, @enumFromInt(i));
    return days * 86400 + @as(i64, h) * 3600 + @as(i64, m) * 60 + s;
}
pub fn httpSeconds(raw: S) !i64 {
    if (raw.len != 29 or !std.mem.endsWith(u8, raw, " GMT")) return error.InvalidTime;
    for (months, 1..) |m, i| if (c.eq(raw[8..11], m)) {
        return toSeconds(try digits(raw[12..16]), @intCast(i), try digits(raw[5..7]), raw[17..25]);
    };
    return error.InvalidTime;
}
pub fn parseIso(raw: S) !i64 {
    if (raw.len < 20 or raw[4] != '-' or raw[7] != '-' or raw[10] != 'T') return error.InvalidTime;
    var sec = try toSeconds(try digits(raw[0..4]), try digits(raw[5..7]), try digits(raw[8..10]), raw[11..19]);
    var i: usize = 19;
    var ms: i64 = 0;
    if (raw[i] == '.') {
        i += 1;
        const first = i;
        while (i < raw.len and std.ascii.isDigit(raw[i])) : (i += 1) {}
        if (first == i or i - first > 9) return error.InvalidTime;
        for (0..3) |j| ms = ms * 10 + (if (first + j < i) raw[first + j] - '0' else 0);
    }
    const tz = raw[i..];
    if (!c.eq(tz, "Z")) {
        if ((tz.len != 5 and tz.len != 6) or (tz[0] != '+' and tz[0] != '-') or (tz.len == 6 and tz[3] != ':')) return error.InvalidTime;
        const h = try digits(tz[1..3]);
        const m = try digits(tz[tz.len - 2 ..]);
        if (h > 23 or m > 59) return error.InvalidTime;
        const offset = (@as(i64, h) * 60 + m) * 60;
        sec += if (tz[0] == '+') -offset else offset;
    }
    if (sec < 0 or sec > max_seconds) return error.InvalidTime;
    return sec * 1000 + ms;
}
pub fn eventTime(a: A, io: std.Io, val: c.V) !S {
    const ms: i64 = switch (val) {
        .null => std.Io.Timestamp.now(io, .real).toMilliseconds(),
        .string => try parseIso(val.string),
        else => blk: {
            const n = try c.asFloat(val);
            if (n < 0 or n > max_seconds) return error.InvalidTime;
            break :blk @intFromFloat(n * 1000);
        },
    };
    return format(a, ms, .iso);
}
test "UTC timestamp round trips and time zones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Thu, 01 Jan 1970 00:00:00 GMT", try format(a, 0, .http));
    const ms = try parseIso("2024-03-01T01:30:00.125+02:00");
    try std.testing.expectEqualStrings("2024-02-29T23:30:00.125Z", try format(a, ms, .iso));
    try std.testing.expectEqual(@divTrunc(ms, 1000), try httpSeconds(try format(a, ms, .http)));
    try std.testing.expectError(error.InvalidTime, parseIso("2025-02-29T00:00:00Z"));
    try std.testing.expectError(error.InvalidTime, parseIso("2025-01-01T00:00:00."));
}
