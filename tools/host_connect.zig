//! Standalone diagnostic for a Zig 0.16 Io.Threaded.Future wake observed
//! under Linux Memcheck. This only imports std. See MEMORY.md for commands.
const std = @import("std");

fn exercise(client: std.Io) !void {
    const io = std.testing.io;
    const local = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try local.listen(io, .{});
    defer listener.deinit(io);
    const host = std.Io.net.HostName{ .bytes = "127.0.0.1" };
    for (0..20) |_| {
        const connection = try host.connect(client, listener.socket.address.getPort(), .{ .mode = .stream });
        defer connection.close(client);
        const other = try listener.accept(io);
        defer other.close(io);
    }
}

test "default resolver" {
    try exercise(std.testing.io);
}

test "inline resolver" {
    var direct: std.Io.Threaded = .init_single_threaded;
    try exercise(direct.io());
}
