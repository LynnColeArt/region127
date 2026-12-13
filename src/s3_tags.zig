const std = @import("std");
const c = @import("core.zig");
const xml = @import("s3_xml.zig");
const Context = @import("s3_request.zig");
const S = c.S;
const Tags = std.StringHashMap(S);

fn save(ctx: Context, id: S, tags: Tags) !void {
    const key = try c.join(ctx.a, &.{ "tags", id });
    if (tags.count() == 0) return ctx.db.remove(key);
    var names: std.ArrayList(S) = .empty;
    var it = tags.keyIterator();
    while (it.next()) |name| try names.append(ctx.a, name.*);
    std.mem.sort(S, names.items, {}, c.Store.less);
    var doc: std.Io.Writer.Allocating = .init(ctx.a);
    try doc.writer.writeAll("<Tagging" ++ xml.ns ++ "><TagSet>");
    for (names.items) |name| {
        try doc.writer.print("<Tag><Key>{s}</Key><Value>{s}</Value></Tag>", .{ try c.xml(ctx.a, name), try c.xml(ctx.a, tags.get(name).?) });
    }
    try doc.writer.writeAll("</TagSet></Tagging>");
    try ctx.db.save(key, doc.written());
}

pub fn header(ctx: Context, id: S) !void {
    var tags = Tags.init(ctx.a);
    var pairs = std.mem.splitScalar(u8, ctx.r.header("x-amz-tagging"), '&');
    while (pairs.next()) |pair| {
        var fields = std.mem.splitScalar(u8, pair, '=');
        const name = try c.decode(ctx.a, fields.first(), true);
        if (name.len == 0) continue;
        const value = try c.decode(ctx.a, fields.rest(), true);
        if (!xml.validText(name) or !xml.validText(value)) return error.InvalidTag;
        try tags.put(name, value);
    }
    try save(ctx, id, tags);
}
pub fn handle(ctx: Context, id: S) !c.Response {
    const key = try c.join(ctx.a, &.{ "tags", id });
    switch (ctx.r.method) {
        .GET => {
            const raw = ctx.db.get(key) orelse return error.NoSuchTagSet;
            return .{ .body = try ctx.a.dupe(u8, raw) };
        },
        .PUT => {
            const doc = try xml.parse(ctx.a, try ctx.data(), "Tagging");
            const set = doc.child("TagSet") orelse return error.MalformedXML;
            var tags = Tags.init(ctx.a);
            for (set.children.items) |item| {
                if (!c.eq(item.name, "Tag")) continue;
                const name = try item.field("Key");
                const value = if (item.child("Value")) |v| v.text else "";
                try tags.put(name, value);
            }
            try save(ctx, id, tags);
            return .{};
        },
        .DELETE => {
            try ctx.db.remove(key);
            return .{ .status = .no_content };
        },
        else => return error.MethodNotAllowed,
    }
}
