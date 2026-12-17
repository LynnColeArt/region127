//! EventBridge rate and cron schedule parsing and matching. The HTTP
//! validation in events.zig stays compatible with Flocigo's, so this module
//! only interprets expressions that may have to fire. An expression whose
//! tokens do not parse, or that matches no bucket, simply never fires.
//! Day-of-week numbering follows the fixture grammar: 0 and 7 are Sunday,
//! 1-6 are Monday through Saturday, and names are SUN-SAT.
const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;

const Field = struct {
    // The year field can hold up to 2199; one array covers every field.
    bits: [2201]bool = [_]bool{false} ** 2201,
    any: bool = false,

    fn set(self: *Field, value: usize) void {
        if (value < self.bits.len) self.bits[value] = true;
    }
    fn has(self: Field, value: usize) bool {
        return value < self.bits.len and self.bits[value];
    }
    fn count(self: Field) usize {
        var total: usize = 0;
        for (self.bits) |bit| if (bit) {
            total += 1;
        };
        return total;
    }
};

const DayField = struct {
    field: Field = .{},
    /// Day-of-month tokens: the last day (L), the LW form (last weekday of
    /// the month) and the 15W form (nearest weekday to a day).
    last_dom: bool = false,
    last_weekday: bool = false,
    nearest_weekday: u16 = 0,
    /// Day-of-week tokens: the 1L form (last <weekday> of the month).
    last_of_weekday: u16 = 0,

    fn any(self: DayField) bool {
        return self.field.any;
    }
};

pub const Cron = struct {
    minute: Field,
    hour: Field,
    dom: DayField,
    month: Field,
    dow: DayField,
    year: Field,
};

pub const Kind = union(enum) {
    rate: i64,
    cron: Cron,
};

fn parseDecimal(raw: S) ?usize {
    if (raw.len == 0) return null;
    for (raw) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(usize, raw, 10) catch null;
}

fn leapDay(year: i64) bool {
    return @rem(year, 4) == 0 and (@rem(year, 100) != 0 or @rem(year, 400) == 0);
}

fn daysInMonth(year: i64, month: u16) u16 {
    const lengths = [_]u16{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (month == 2 and leapDay(year)) return 29;
    return lengths[month - 1];
}

/// Day of month for 1970-01-01; 0 = Sunday.
fn weekday(year: i64, month: u16, day: u16) u16 {
    var days: i64 = 0;
    var y: i64 = 1970;
    while (y < year) : (y += 1) days += if (leapDay(y)) 366 else 365;
    var m: u16 = 1;
    while (m < month) : (m += 1) days += daysInMonth(year, m);
    days += day - 1;
    return @intCast(@mod(days + 4, 7));
}

fn parseValue(a: A, raw_in: S, min: usize, max: usize, names: ?[]const S, first: usize) !usize {
    var raw = raw_in;
    if (names) |list| {
        const out = try a.alloc(u8, raw.len);
        for (raw, out) |ch, *dst| dst.* = std.ascii.toUpper(ch);
        raw = out;
        for (list, first..) |name, i| if (std.mem.eql(u8, raw, name)) return i;
    }
    const value = parseDecimal(raw) orelse return error.InvalidSchedule;
    if (value < min or value > max) return error.InvalidSchedule;
    return value;
}

/// One comma-separated member of a field: `n`, a range with optional `/step`,
/// or `*` (with optional `/step`).
fn parseMember(a: A, piece: S, min: usize, max: usize, names: ?[]const S, first: usize, field: *Field) !void {
    if (piece.len == 0) return error.InvalidSchedule;
    var range = piece;
    var step: usize = 1;
    if (std.mem.findScalar(u8, range, '/')) |slash| {
        step = parseDecimal(range[slash + 1 ..]) orelse return error.InvalidSchedule;
        if (step == 0) return error.InvalidSchedule;
        range = range[0..slash];
    }
    var begin: usize = undefined;
    var end: usize = undefined;
    if (c.eq(range, "*")) {
        begin = min;
        end = max;
        if (step == 1) field.any = true;
    } else if (std.mem.findScalar(u8, range, '-')) |dash| {
        begin = try parseValue(a, range[0..dash], min, max, names, first);
        end = try parseValue(a, range[dash + 1 ..], min, max, names, first);
        if (begin > end) return error.InvalidSchedule;
    } else {
        begin = try parseValue(a, range, min, max, names, first);
        end = begin;
    }
    var value = begin;
    while (value <= end) : (value += step) field.set(value);
}

fn parseListField(a: A, raw_in: S, min: usize, max: usize, names: ?[]const S, first: usize, allow_question: bool) !Field {
    var field = Field{};
    const raw = std.mem.trim(u8, raw_in, " \t");
    if (raw.len == 0) return error.InvalidSchedule;
    if (c.eq(raw, "?")) {
        if (!allow_question) return error.InvalidSchedule;
        for (min..max + 1) |value| field.set(value);
        field.any = true;
        return field;
    }
    var pieces = std.mem.splitScalar(u8, raw, ',');
    while (pieces.next()) |piece| try parseMember(a, piece, min, max, names, first, &field);
    return field;
}

const months = [_]S{ "JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC" };
const month_names: []const S = &months;
const day_names = [_]S{ "SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT" };
const day_name_list: []const S = &day_names;

/// Day-of-month field with the L (last day), LW (last weekday of the month)
/// and nW (nearest weekday to n) extensions.
fn parseDayOfMonth(a: A, raw_in: S) !DayField {
    var day = DayField{ .field = .{} };
    const raw = std.mem.trim(u8, raw_in, " \t");
    if (raw.len == 0) return error.InvalidSchedule;
    var pieces = std.mem.splitScalar(u8, raw, ',');
    while (pieces.next()) |piece| {
        if (c.eq(piece, "?")) {
            day.field = try parseListField(a, piece, 1, 31, null, 0, true);
            continue;
        }
        if (c.eq(piece, "*")) {
            var value: usize = 1;
            while (value <= 31) : (value += 1) day.field.set(value);
            day.field.any = true;
            continue;
        }
        if (c.eq(piece, "L")) {
            day.last_dom = true;
            continue;
        }
        if (c.eq(piece, "LW")) {
            day.last_weekday = true;
            continue;
        }
        if (std.mem.endsWith(u8, piece, "W") and piece.len > 1) {
            const number = parseDecimal(piece[0 .. piece.len - 1]) orelse return error.InvalidSchedule;
            if (number == 0 or number > 31 or day.nearest_weekday != 0 or day.last_weekday) return error.InvalidSchedule;
            day.nearest_weekday = @intCast(number);
            continue;
        }
        try parseMember(a, piece, 1, 31, null, 0, &day.field);
    }
    return day;
}

/// Day-of-week field with the L (last day of the week) and nL (last <n>
/// weekday of the month) extensions. AWS numbers the week 1=Sunday through
/// 7=Saturday with 0 as a Sunday alias; the stored bits use 0=Sunday.
fn parseDayOfWeek(a: A, raw_in: S) !DayField {
    var day = DayField{ .field = .{} };
    const raw = std.mem.trim(u8, raw_in, " \t");
    if (raw.len == 0) return error.InvalidSchedule;
    var pieces = std.mem.splitScalar(u8, raw, ',');
    while (pieces.next()) |piece| {
        if (c.eq(piece, "?")) {
            var value: usize = 0;
            while (value <= 6) : (value += 1) day.field.set(value);
            day.field.any = true;
            continue;
        }
        if (c.eq(piece, "*")) {
            var value: usize = 0;
            while (value <= 6) : (value += 1) day.field.set(value);
            day.field.any = true;
            continue;
        }
        if (c.eq(piece, "L")) {
            day.field.set(6); // Saturday, the last day of the week
            continue;
        }
        if (std.mem.endsWith(u8, piece, "L") and piece.len > 1) {
            const number = parseDecimal(piece[0 .. piece.len - 1]) orelse return error.InvalidSchedule;
            if (number == 0 or number > 7 or day.last_of_weekday != 0) return error.InvalidSchedule;
            day.last_of_weekday = @intCast(number);
            continue;
        }
        var listed = Field{};
        try parseMember(a, piece, 0, 7, day_name_list, 1, &listed);
        var aws: usize = 0;
        while (aws <= 7) : (aws += 1) {
            if (!listed.has(aws)) continue;
            if (aws == 0) day.field.set(0) else day.field.set(aws - 1);
        }
    }
    return day;
}

pub fn parse(a: A, expr_in: S) !Kind {
    const expr = std.mem.trim(u8, expr_in, " \t\r\n");
    if (c.starts(expr, "rate(") and std.mem.endsWith(u8, expr, ")")) {
        var parts = std.mem.tokenizeAny(u8, expr[5 .. expr.len - 1], " \t");
        const count = std.fmt.parseInt(i64, parts.next() orelse return error.InvalidSchedule, 10) catch return error.InvalidSchedule;
        const unit = parts.next() orelse return error.InvalidSchedule;
        if (count <= 0 or parts.next() != null) return error.InvalidSchedule;
        const seconds: i64 = if (c.eq(unit, "minute") or c.eq(unit, "minutes"))
            count * 60
        else if (c.eq(unit, "hour") or c.eq(unit, "hours"))
            count * 3600
        else if (c.eq(unit, "day") or c.eq(unit, "days"))
            count * 86400
        else
            return error.InvalidSchedule;
        return .{ .rate = seconds };
    }
    if (!c.starts(expr, "cron(") or !std.mem.endsWith(u8, expr, ")")) return error.InvalidSchedule;
    var tokens = std.mem.tokenizeAny(u8, expr[5 .. expr.len - 1], " \t");
    var fields: [7]S = undefined;
    var count: usize = 0;
    while (tokens.next()) |token| {
        if (count == fields.len) return error.InvalidSchedule;
        fields[count] = token;
        count += 1;
    }
    if (count != 6 and count != 7) return error.InvalidSchedule;
    var cron = Cron{
        .minute = try parseListField(a, fields[0], 0, 59, null, 0, false),
        .hour = try parseListField(a, fields[1], 0, 23, null, 0, false),
        .dom = try parseDayOfMonth(a, fields[2]),
        .month = try parseListField(a, fields[3], 1, 12, month_names, 1, false),
        .dow = try parseDayOfWeek(a, fields[4]),
        .year = undefined,
    };
    if (cron.dow.field.has(7)) {
        cron.dow.field.set(6);
        cron.dow.field.bits[7] = false;
    }
    // Six fields end with the year. Seven-field expressions keep the last
    // field as the year and ignore the sixth, matching Flocigo's loose
    // grammar; a seventh field out of range fails the parse and never fires.
    cron.year = try parseListField(a, fields[count - 1], 1970, 2199, null, 0, false);
    return .{ .cron = cron };
}

/// Does the epoch-second timestamp satisfy the cron expression?
pub fn cronMatches(cron: Cron, now: i64) bool {
    if (now < 0) return false;
    const epoch = std.time.epoch;
    const seconds = epoch.EpochSeconds{ .secs = @intCast(now) };
    const day_number = seconds.getEpochDay();
    const date = day_number.calculateYearDay();
    const md = date.calculateMonthDay();
    const daytime = seconds.getDaySeconds();
    const minute = daytime.getMinutesIntoHour();
    const hour = daytime.getHoursIntoDay();
    const month: u16 = @intFromEnum(md.month);
    const dom: u16 = @intCast(md.day_index + 1);
    const dow: u16 = @intCast(@mod(day_number.day + 4, 7)); // 0 = Sunday
    if (!cron.minute.has(minute) or !cron.hour.has(hour) or !cron.month.has(month) or !cron.year.has(date.year)) return false;
    const dom_restricted = !cron.dom.any() and (cron.dom.field.count() > 0 or cron.dom.nearest_weekday != 0 or cron.dom.last_weekday or cron.dom.last_dom);
    const dow_restricted = !cron.dow.any() and (cron.dow.field.count() > 0 or cron.dow.last_of_weekday != 0);
    if (dom_restricted and dow_restricted) return domMatch(cron, date.year, month, dom) or dowMatch(cron, @intCast(date.year), month, dom, dow);
    if (dom_restricted) return domMatch(cron, date.year, month, dom);
    if (dow_restricted) return dowMatch(cron, date.year, month, dom, dow);
    return true;
}

fn domMatch(cron: Cron, year: i64, month: u16, dom: u16) bool {
    if (cron.dom.field.has(dom)) return true;
    if (cron.dom.nearest_weekday != 0 and nearestWeekday(year, month, @intCast(cron.dom.nearest_weekday)) == dom) return true;
    if (cron.dom.last_weekday and nearestWeekday(year, month, daysInMonth(year, month)) == dom) return true;
    if (cron.dom.last_dom and dom == daysInMonth(year, month)) return true;
    return false;
}

fn dowMatch(cron: Cron, year: i64, month: u16, dom: u16, dow: u16) bool {
    if (cron.dow.field.has(dow)) return true;
    if (cron.dow.last_of_weekday != 0 and lastDayOfWeek(year, month, @intCast(cron.dow.last_of_weekday - 1)) == dom) return true;
    return false;
}

fn lastDayOfWeek(year: i64, month: u16, weekday_number: u16) u16 {
    var day = daysInMonth(year, month);
    while (weekday(year, month, day) != weekday_number) day -= 1;
    return day;
}

/// Nearest weekday to `day` inside the month: a Saturday moves back to
/// Friday, a Sunday forward to Monday, never leaving the month.
fn nearestWeekday(year: i64, month: u16, day: u16) u16 {
    const last = daysInMonth(year, month);
    const kind = weekday(year, month, day);
    if (kind != 0 and kind != 6) return day;
    if (kind == 6 and day > 1 and weekday(year, month, day - 1) != 0) return day - 1;
    var probe = day;
    while (probe < last and (weekday(year, month, probe) == 0 or weekday(year, month, probe) == 6)) probe += 1;
    if (weekday(year, month, probe) != 0 and weekday(year, month, probe) != 6) return probe;
    probe = day;
    while (probe > 1 and (weekday(year, month, probe) == 0 or weekday(year, month, probe) == 6)) probe -= 1;
    return probe;
}

/// Return the due bucket at or before `now`, or null when the schedule is
/// not due. Rate schedules are anchored at the rule's anchor time; the
/// anchor bucket itself is not due, the first fire lands one interval after
/// the rule becomes active.
pub fn due(kind: Kind, anchor: i64, last: i64, now: i64) ?i64 {
    switch (kind) {
        .rate => |interval| {
            if (interval <= 0 or now < anchor) return null;
            const elapsed = now - anchor;
            if (elapsed < interval) return null;
            const bucket = anchor + @divFloor(elapsed, interval) * interval;
            if (bucket <= last) return null;
            return bucket;
        },
        .cron => |cron| {
            if (!cronMatches(cron, now)) return null;
            const bucket = @divFloor(now, 60) * 60;
            if (bucket <= last) return null;
            return bucket;
        },
    }
}

const allocator = std.testing.allocator;

const Epoch = struct {
    fn at(year: i64, month: u16, day: u16, hour: u16, minute: u16) i64 {
        var days: i64 = 0;
        var y: i64 = 1970;
        while (y < year) : (y += 1) days += if (@rem(y, 4) == 0 and (@rem(y, 100) != 0 or @rem(y, 400) == 0)) 366 else 365;
        var m: u16 = 1;
        while (m < month) : (m += 1) days += daysInMonth(year, m);
        days += day - 1;
        return (days * 86400) + @as(i64, hour) * 3600 + @as(i64, minute) * 60;
    }
};

test "rate buckets fire after the interval and skip consumed ones" {
    const t = std.testing;
    const kind = try parse(std.heap.page_allocator, "rate(1 minute)");
    try t.expectEqual(@as(?i64, null), due(kind, 100, 0, 100));
    try t.expectEqual(@as(?i64, null), due(kind, 100, 0, 159));
    try t.expectEqual(@as(?i64, 160), due(kind, 100, 0, 160));
    try t.expectEqual(@as(?i64, null), due(kind, 100, 160, 160));
    try t.expectEqual(@as(?i64, null), due(kind, 100, 0, 99));
    const hours = try parse(std.heap.page_allocator, "rate(2 hours)");
    try t.expectEqual(@as(?i64, 7200), due(hours, 0, 0, 7200));
    try t.expectEqual(@as(?i64, null), due(hours, 0, 0, 7199));
    try t.expectEqual(@as(?i64, null), due(hours, 10, 0, 0));
}

test "cron fields cover ranges, steps, lists, names and weekdays" {
    const t = std.testing;
    const a = std.heap.page_allocator;
    // Noon every day. The year field is the sixth token.
    const noon = try parse(a, "cron(0 12 * * ? *)");
    const monday = Epoch.at(2024, 1, 15, 12, 0); // Monday
    try t.expectEqual(true, cronMatches(noon.cron, monday));
    try t.expectEqual(false, cronMatches(noon.cron, monday + 60));
    // Steps and ranges.
    const every5 = try parse(a, "cron(*/5 * * * ? *)");
    try t.expectEqual(true, cronMatches(every5.cron, monday));
    try t.expectEqual(false, cronMatches(every5.cron, monday + 60));
    const office = try parse(a, "cron(0 8-17 1-15 JAN-MAR ? *)");
    try t.expectEqual(true, cronMatches(office.cron, Epoch.at(2024, 1, 10, 17, 0)));
    try t.expectEqual(false, cronMatches(office.cron, Epoch.at(2024, 1, 10, 18, 0)));
    const weekend = try parse(a, "cron(0 12 * * SAT *)");
    try t.expectEqual(false, cronMatches(weekend.cron, monday));
    try t.expectEqual(true, cronMatches(weekend.cron, Epoch.at(2024, 1, 20, 12, 0))); // Saturday
    // AWS numbers the day-of-week 1=Sunday through 7=Saturday; 0 is an
    // alias for Sunday.
    const seven = try parse(a, "cron(0 12 * * 7 *)");
    try t.expectEqual(true, cronMatches(seven.cron, Epoch.at(2024, 1, 20, 12, 0))); // Saturday
    try t.expectEqual(false, cronMatches(seven.cron, Epoch.at(2024, 1, 21, 12, 0)));
    const zero = try parse(a, "cron(0 12 * * 0 *)");
    try t.expectEqual(true, cronMatches(zero.cron, Epoch.at(2024, 1, 21, 12, 0)));
}

test "cron month-end tokens use the real calendar" {
    const t = std.testing;
    const a = std.heap.page_allocator;
    // Last day of the month: Feb 29 in a leap year, Feb 28 otherwise.
    const last_dom = try parse(a, "cron(0 0 L * ? *)");
    try t.expectEqual(true, cronMatches(last_dom.cron, Epoch.at(2024, 2, 29, 0, 0)));
    try t.expectEqual(false, cronMatches(last_dom.cron, Epoch.at(2024, 2, 28, 0, 0)));
    try t.expectEqual(true, cronMatches(last_dom.cron, Epoch.at(2023, 2, 28, 0, 0)));
    // Nearest weekday to the 1st of June 2024 (a Saturday) moves to Monday.
    const first_weekday = try parse(a, "cron(0 0 1W * ? *)");
    try t.expectEqual(true, cronMatches(first_weekday.cron, Epoch.at(2024, 6, 3, 0, 0)));
    try t.expectEqual(false, cronMatches(first_weekday.cron, Epoch.at(2024, 6, 4, 0, 0)));
    // Last Monday of August 2024 is the 26th.
    const last_monday = try parse(a, "cron(0 0 ? * 2L *)");
    try t.expectEqual(true, cronMatches(last_monday.cron, Epoch.at(2024, 8, 26, 0, 0)));
    try t.expectEqual(false, cronMatches(last_monday.cron, Epoch.at(2024, 8, 19, 0, 0)));
    // Both restricted day fields combine with OR, as AWS documents.
    const either = try parse(a, "cron(0 0 1 1 2 *)"); // Jan 1st or Mondays in Jan
    try t.expectEqual(true, cronMatches(either.cron, Epoch.at(2024, 1, 1, 0, 0)));
    try t.expectEqual(false, cronMatches(either.cron, Epoch.at(2024, 1, 9, 0, 0))); // Tuesday
}

test "invalid expressions never parse" {
    const t = std.testing;
    const a = std.heap.page_allocator;
    for ([_]S{
        "today",
        "cron(*)",
        "rate(0 days)",
        "rate(1)",
        "rate(1 weeks)",
        "cron(61 * * * ? *)",
        "cron(0 24 * * ? *)",
        "cron(0 12 * 13 *)",
        "cron(0 12 * * 8 *)",
        "cron(0 12 * x ? *)",
        "cron(0 12 * * ? 6)",
        "cron(0 12",
        "cron(0 12 * L2 ? *)",
        "cron(0 12 * ? * 9L)",
        "cron(0 12 * /0 ? *)",
        "cron(0 12 1- * ? *)",
    }) |value| {
        try t.expectError(error.InvalidSchedule, parse(a, value));
    }
}
