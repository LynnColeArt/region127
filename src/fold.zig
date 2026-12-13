//! Unicode simple folding for EventBridge equalIgnoreCase. Map each scalar
//! to the smallest member of its simple-fold cycle, with no normalization
//! or multi-code-point expansion. The generator checks all Unicode scalars.
const std = @import("std");
const Range = [4]u21; // first, last, stride, mapped first
const ranges: []const Range = @import("fold_ranges.zon");

fn canonical(code: u21) u21 {
    if (code <= 127) return std.ascii.toUpper(@intCast(code));
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const first, const last, const stride, const target = ranges[mid];
        if (code < first) {
            hi = mid;
        } else if (code > last) {
            lo = mid + 1;
        } else {
            const delta = code - first;
            return if (delta % stride == 0) target + delta else code;
        }
    }
    return code;
}

pub fn equal(left: []const u8, right: []const u8) bool {
    var a = (std.unicode.Utf8View.init(left) catch return false).iterator();
    var b = (std.unicode.Utf8View.init(right) catch return false).iterator();
    while (a.nextCodepoint()) |x| {
        const y = b.nextCodepoint() orelse return false;
        if (x != y and canonical(x) != canonical(y)) return false;
    }
    return b.nextCodepoint() == null;
}

test "non-overlapping simple fold ranges map only to canonical scalars" {
    const t = std.testing;
    for (ranges, 0..) |r, i| {
        const first, const last, const stride, const mapped = r;
        if (i != 0) try t.expect(ranges[i - 1][1] < first);
        try t.expect(first <= last and mapped < first and (stride == 1 or stride == 2));
        var x = first;
        while (x <= last) : (x += 1) {
            const offset = x - first;
            const expected = if (offset % stride == 0) mapped + offset else x;
            try t.expectEqual(expected, canonical(x));
            try t.expectEqual(expected, canonical(expected));
        }
    }
    try t.expect(equal("kſΣé", "KSςÉ"));
    try t.expect(!equal("ß", "SS"));
    try t.expect(!equal("\xff", "\xff"));
}
