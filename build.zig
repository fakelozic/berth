//! `zig build` builds berth into zig-out/bin, `zig build test` runs every test.
//! Release: `-Doptimize=safe`.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const release = optimize != .debug;

    const options = b.addOptions();
    options.addOption([]const u8, "version", b.option([]const u8, "version", "The version berth reports") orelse "0.1.0");

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = b.option(bool, "strip", "Leave out symbols (default: in release builds)") orelse release,
        // No libc: one static program. Safe builds check every slice and integer instead of
        // relying on stack canaries, which would need libc.
        .link_libc = false,
    });
    module.addOptions("build_options", options);
    const exe = b.addExecutable(.{ .name = "berth", .root_module = module });
    exe.pie = true;
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = module });
    b.step("test", "Run every test").dependOn(&b.addRunArtifact(tests).step);
}
