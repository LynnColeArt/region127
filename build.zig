const std = @import("std");
pub fn build(b: *std.Build) void {
    const opt = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{});
    const module = b.addModule("flocizig", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = opt,
    });
    const exe = b.addExecutable(.{ .name = "flocizig", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = opt,
        .strip = opt != .Debug,
    }) });
    b.installArtifact(exe);
    const example = b.addExecutable(.{ .name = "flocizig-example", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/embedded.zig"),
        .target = target,
        .optimize = opt,
        .imports = &.{.{ .name = "flocizig", .module = module }},
    }) });
    b.step("example", "Run the embedded S3 example").dependOn(&b.addRunArtifact(example).step);
    const tests = b.addTest(.{ .root_module = exe.root_module });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}
