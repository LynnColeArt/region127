const std = @import("std");
pub fn build(b: *std.Build) void {
    const opt = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{});
    const module = b.addModule("region127", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = opt,
    });
    const exe = b.addExecutable(.{ .name = "region127", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = opt,
        .strip = opt != .Debug,
    }) });
    b.installArtifact(exe);
    const example = b.addExecutable(.{ .name = "region127-example", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/embedded.zig"),
        .target = target,
        .optimize = opt,
        .imports = &.{.{ .name = "region127", .module = module }},
    }) });
    b.step("example", "Run the embedded S3 example").dependOn(&b.addRunArtifact(example).step);
    const importer = b.addExecutable(.{ .name = "region127-import-go", .root_module = b.createModule(.{
        .root_source_file = b.path("src/import_go.zig"),
        .target = target,
        .optimize = opt,
        .strip = opt != .Debug,
    }) });
    const migrate = b.addRunArtifact(importer);
    if (b.args) |args| migrate.addArgs(args);
    b.step("migrate", "Import Flocigo snapshots into a new directory").dependOn(&migrate.step);
    b.step("migration-tool", "Install the offline importer").dependOn(&b.addInstallArtifact(importer, .{}).step);
    const tests = b.addTest(.{ .root_module = exe.root_module });
    const run_tests = b.addRunArtifact(tests);
    if (b.option([]const u8, "error-cases", "Error fixtures from Flocigo's internal/errmap")) |path| {
        run_tests.addFileInput(.{ .cwd_relative = path });
        run_tests.setEnvironmentVariable("REGION127_ERROR_CASES", path);
    }
    b.step("test", "Run unit tests").dependOn(&run_tests.step);
}
