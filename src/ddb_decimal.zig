// DynamoDB numbers are decimal strings. Store significant digits and the
// exponent of the leading digit, so comparisons and updates never round a
// large integer through f64. Unused digits are zero for lexicographic order.
const std = @import("std");
const c = @import("core.zig");
const S = c.S;
const Order = std.math.Order;
const Decimal = @This();

negative: bool = false,
digits: [38]u8 = @splat(0),
len: usize = 0,
exp: i32 = 0,

const min_exp = -130;
const max_exp = 125;
const low = min_exp - 37;
const high = max_exp + 1;

pub fn parse(text: S) !Decimal {
    if (text.len == 0 or text.len > 512) return error.InvalidNumber;
    var n = Decimal{};
    var pos: usize = 0;
    if (text[0] == '-' or text[0] == '+') {
        n.negative = text[0] == '-';
        pos += 1;
    }
    var point = false;
    var seen = false;
    var leading = true;
    var significant: usize = 0;
    while (pos < text.len) : (pos += 1) {
        const b = text[pos];
        if (b == 'e' or b == 'E') break;
        if (b == '.' and !point) {
            point = true;
            continue;
        }
        if (!std.ascii.isDigit(b)) return error.InvalidNumber;
        seen = true;
        if (leading and b == '0') {
            if (point) n.exp -= 1;
            continue;
        }
        if (leading) {
            if (point) n.exp -= 1;
            leading = false;
        } else if (!point) n.exp += 1;
        significant += 1;
        if (b != '0') {
            if (significant > n.digits.len) return error.InvalidNumber;
            n.digits[significant - 1] = b - '0';
            n.len = significant;
        }
    }
    if (!seen) return error.InvalidNumber;
    if (pos < text.len) {
        const tail = text[pos + 1 ..];
        if (std.mem.findScalar(u8, tail, '_') != null) return error.InvalidNumber;
        n.exp += try std.fmt.parseInt(i16, tail, 10);
    }
    if (n.len == 0) return .{};
    if (n.exp < min_exp or n.exp > max_exp) return error.InvalidNumber;
    return n;
}

pub fn formatNumber(self: Decimal, a: c.A) !S {
    if (self.len == 0) return a.dupe(u8, "0");
    var buf: [200]u8 = undefined;
    var len: usize = 0;
    if (self.negative) {
        buf[0] = '-';
        len = 1;
    }
    var pos: i32 = @max(0, self.exp);
    const end = @min(0, self.exp - @as(i32, @intCast(self.len)) + 1);
    while (pos >= end) : (pos -= 1) {
        if (pos == -1) {
            buf[len] = '.';
            len += 1;
        }
        buf[len] = '0' + self.digit(pos);
        len += 1;
    }
    return a.dupe(u8, buf[0..len]);
}

fn digit(n: Decimal, power: i32) u8 {
    const pos = n.exp - power;
    if (pos < 0 or pos >= n.len) return 0;
    return n.digits[@intCast(pos)];
}
fn magnitude(x: Decimal, y: Decimal) Order {
    if (x.len == 0 or y.len == 0) return std.math.order(x.len, y.len);
    if (x.exp != y.exp) return std.math.order(x.exp, y.exp);
    return std.mem.order(u8, &x.digits, &y.digits);
}
pub fn order(x: Decimal, y: Decimal) Order {
    if (x.negative != y.negative) return if (x.negative) .lt else .gt;
    return if (x.negative) magnitude(y, x) else magnitude(x, y);
}

pub fn add(x: Decimal, other: Decimal, subtract: bool) !Decimal {
    var y = other;
    if (subtract and y.len != 0) y.negative = !y.negative;
    const swap = magnitude(x, y) == .lt;
    const big = if (swap) y else x;
    const small = if (swap) x else y;
    var digits: [high - low + 1]u8 = undefined;
    var carry: i32 = 0;
    var power: i32 = low;
    while (power <= high) : (power += 1) {
        const b: i32 = small.digit(power);
        const sum = carry + big.digit(power) + (if (big.negative == small.negative) b else -b);
        digits[@intCast(high - power)] = @intCast(@mod(sum, 10));
        carry = @divFloor(sum, 10);
    }
    const first = std.mem.findNone(u8, &digits, &.{0}) orelse return .{};
    const tail = std.mem.trimEnd(u8, digits[first..], &.{0});
    const exp = high - @as(i32, @intCast(first));
    if (tail.len > 38 or exp > max_exp or exp < min_exp) return error.InvalidNumber;
    var result = Decimal{ .negative = big.negative, .exp = exp, .len = tail.len };
    @memcpy(result.digits[0..tail.len], tail);
    return result;
}

test "decimal grammar, normalization and precision" {
    const a = std.testing.allocator;
    for ([_][2]S{ .{ "0", "0" }, .{ "-0.00", "0" }, .{ "-.0025E3", "-2.5" }, .{ "010.0200", "10.02" }, .{ "001e3", "1000" }, .{ "1.20e-2", "0.012" } }) |pair| {
        const s = try (try parse(pair[0])).formatNumber(a);
        defer a.free(s);
        try std.testing.expectEqualStrings(pair[1], s);
    }
    for ([_]S{ "", "1e-131", "1e126", "1..1", "1e", "x", "1_0", ".", "1234567890" ** 4 ++ "1" }) |bad| {
        if (parse(bad)) |_| return error.AcceptedBadNumber else |_| {}
    }
    for ([_][3]S{ .{ "0.1", "0.2", "0.3" }, .{ "-4", "2", "-2" }, .{ "0.099", "-0.1", "-0.001" }, .{ "9.99", "0.01", "10" }, .{ "9007199254740992", "1", "9007199254740993" }, .{ "-1", "1", "0" } }) |row| {
        const x = try parse(row[0]);
        const y = try parse(row[1]);
        const result = try x.add(y, false);
        const s = try result.formatNumber(a);
        defer a.free(s);
        try std.testing.expectEqualStrings(row[2], s);
        try std.testing.expectEqual(Order.eq, x.order(try result.add(y, true)));
    }
    try std.testing.expectError(error.InvalidNumber, (try parse("1e125")).add(try parse("1e-130"), false));
}
