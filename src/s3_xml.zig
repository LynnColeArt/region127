// Small, non-validating XML reader for S3's element-only request documents.
// Only predefined and numeric entities are supported. DTDs are rejected.
// Input, document depth, and total element count have independent bounds.
const std = @import("std");
const c = @import("core.zig");
const A = c.A;
const S = c.S;
const eq = c.eq;
const Node = @This();

name: S,
text: S = "",
children: std.ArrayList(Node) = .empty,
pub const ns = " xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"";
pub const owner = "<Owner><ID>floci</ID><DisplayName>floci</DisplayName></Owner>";
pub const initiator = "<Initiator><ID>floci</ID><DisplayName>floci</DisplayName></Initiator>";
pub const acl = "<AccessControlPolicy" ++ ns ++ ">" ++ owner ++
    "<AccessControlList><Grant><Grantee xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" xsi:type=\"CanonicalUser\">" ++
    "<ID>floci</ID><DisplayName>floci</DisplayName></Grantee><Permission>FULL_CONTROL</Permission>" ++
    "</Grant></AccessControlList></AccessControlPolicy>";

pub fn child(self: Node, tag: S) ?Node {
    for (self.children.items) |n| if (eq(n.name, tag)) return n;
    return null;
}
pub fn field(self: Node, tag: S) !S {
    const n = self.child(tag) orelse return error.MalformedXML;
    if (n.children.items.len > 0) return error.MalformedXML;
    return n.text;
}

const spaces = " \t\r\n";
const Reader = struct {
    a: A,
    rest: S,
    nodes: usize = 0,

    fn skip(self: *Reader) void {
        self.rest = std.mem.trimStart(u8, self.rest, spaces);
    }
    fn eat(self: *Reader, s: S) bool {
        if (!c.starts(self.rest, s)) return false;
        self.rest = self.rest[s.len..];
        return true;
    }
    fn to(self: *Reader, marker: S) !S {
        const stop = std.mem.find(u8, self.rest, marker) orelse return error.MalformedXML;
        const result = self.rest[0..stop];
        self.rest = self.rest[stop + marker.len ..];
        return result;
    }
    fn misc(self: *Reader) !bool {
        if (self.eat("<!--")) {
            const comment = try self.to("-->");
            if (std.mem.find(u8, comment, "--") != null) return error.MalformedXML;
        } else if (self.eat("<?")) {
            _ = try self.to("?>");
        } else return false;
        return true;
    }
    fn outside(self: *Reader) !void {
        self.skip();
        while (try self.misc()) self.skip();
    }
    fn name(self: *Reader) !S {
        const raw = self.rest;
        if (raw.len == 0 or (!std.ascii.isAlphabetic(raw[0]) and raw[0] != '_')) return error.MalformedXML;
        var pos: usize = 0;
        while (pos < raw.len) : (pos += 1) {
            const ch = raw[pos];
            if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "_:.-", ch) == null) break;
        }
        self.rest = raw[pos..];
        return raw[0..pos];
    }
    fn attribute(self: *Reader) !void {
        _ = try self.name();
        self.skip();
        if (!self.eat("=")) return error.MalformedXML;
        self.skip();
        const quotes: S = if (self.eat("\"")) "\"" else if (self.eat("'")) "'" else return error.MalformedXML;
        const bytes = try self.to(quotes);
        if (std.mem.findScalar(u8, bytes, '<') != null) return error.MalformedXML;
        _ = try unescape(self.a, bytes);
    }
    fn element(self: *Reader, depth: usize) anyerror!Node {
        if (depth >= 32 or self.nodes >= 50000 or !self.eat("<")) return error.MalformedXML;
        self.nodes += 1;
        const raw = try self.name();
        var n = Node{ .name = c.suffix(raw, ':') };
        if (n.name.len == 0) return error.MalformedXML;
        while (true) {
            const len = self.rest.len;
            self.skip();
            if (self.eat("/>")) return n;
            if (self.eat(">")) break;
            if (len == self.rest.len) return error.MalformedXML;
            try self.attribute();
        }
        var body: std.Io.Writer.Allocating = .init(self.a);
        while (true) {
            if (self.rest.len == 0) return error.MalformedXML;
            if (self.eat("</")) {
                if (!eq(try self.name(), raw)) return error.MalformedXML;
                self.skip();
                if (!self.eat(">")) return error.MalformedXML;
                n.text = body.written();
                return n;
            }
            if (try self.misc()) continue;
            if (self.eat("<![CDATA[")) {
                try body.writer.writeAll(try self.to("]]>"));
            } else if (self.rest[0] == '<') {
                const nested = try self.element(depth + 1);
                try n.children.append(self.a, nested);
            } else {
                const pos = std.mem.findScalar(u8, self.rest, '<') orelse return error.MalformedXML;
                const bytes = self.rest[0..pos];
                if (std.mem.find(u8, bytes, "]]>") != null) return error.MalformedXML;
                try body.writer.writeAll(try unescape(self.a, bytes));
                self.rest = self.rest[pos..];
            }
        }
    }
};
fn valid(cp: u21) bool {
    return cp == 9 or cp == 10 or cp == 13 or (cp >= 0x20 and cp <= 0xd7ff) or (cp >= 0xe000 and cp <= 0xfffd) or (cp >= 0x10000 and cp <= 0x10ffff);
}
pub fn validText(bytes: S) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| if (!valid(cp)) return false;
    return true;
}
fn unescape(a: A, bytes: S) !S {
    if (std.mem.findScalar(u8, bytes, '&') == null) return bytes;
    var w: std.Io.Writer.Allocating = .init(a);
    var s = bytes;
    while (std.mem.findScalar(u8, s, '&')) |i| {
        try w.writer.writeAll(s[0..i]);
        s = s[i + 1 ..];
        const end = std.mem.findScalar(u8, s, ';') orelse return error.MalformedXML;
        const ref = s[0..end];
        s = s[end + 1 ..];
        if (c.starts(ref, "#")) {
            const hex = c.starts(ref, "#x");
            const digits = ref[if (hex) @as(usize, 2) else 1..];
            if (digits.len == 0 or std.mem.findAny(u8, digits, "_+-") != null) return error.MalformedXML;
            const cp = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch return error.MalformedXML;
            if (!valid(cp)) return error.MalformedXML;
            var buffer: [4]u8 = undefined;
            const len = try std.unicode.utf8Encode(cp, &buffer);
            try w.writer.writeAll(buffer[0..len]);
        } else {
            try w.writer.writeByte(if (eq(ref, "lt")) '<' else if (eq(ref, "gt")) '>' else if (eq(ref, "quot")) '"' else if (eq(ref, "apos")) '\'' else if (eq(ref, "amp")) '&' else return error.MalformedXML);
        }
    }
    try w.writer.writeAll(s);
    return w.written();
}
pub fn parse(a: A, bytes: S, tag: S) !Node {
    if (!validText(bytes)) return error.MalformedXML;
    var reader = Reader{ .a = a, .rest = bytes };
    _ = reader.eat("\xef\xbb\xbf");
    try reader.outside();
    const root = try reader.element(0);
    try reader.outside();
    if (!eq(root.name, tag) or reader.rest.len != 0) return error.MalformedXML;
    return root;
}
test "S3 documents accept namespaces and decode text once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try parse(a,
        \\<?xml version="1.0"?><s:Tagging xmlns:s='example'><s:Key>a&amp;lt;&#65;&#x1F603;<![CDATA[<b>]]></s:Key><!-- text --><Value /></s:Tagging>
    , "Tagging");
    try std.testing.expectEqualStrings("a&lt;A😃<b>", try doc.field("Key"));
    try std.testing.expectEqualStrings("", try doc.field("Value"));
    for ([_]S{ "<a>&unknown;</a>", "<a></b>", "<a></a><a/>", "<a>", "<!DOCTYPE a><a/>", "<a>&#xD800;</a>", "<a>&#0;</a>", "<a>" ** 33 ++ "</a>" ** 33 }) |bytes| {
        try std.testing.expectError(error.MalformedXML, parse(a, bytes, "a"));
    }
}
