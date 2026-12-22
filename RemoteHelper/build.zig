const std = @import("std");
const zon = @import("build.zig.zon");

/// Everything Archipel would ship: one static binary per Linux architecture
/// and one per Mac architecture.
const release_targets: []const std.Target.Query = &.{
    .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl },
    .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl },
    .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 13, .minor = 0, .patch = 0 } } },
    .{ .cpu_arch = .x86_64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 13, .minor = 0, .patch = 0 } } },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);

    b.installArtifact(executable(b, "archipel-remote", "src/main.zig", target, optimize, options));

    // The harness renders helper output with this. It is never shipped.
    const vt_dump = executable(b, "vt-dump", "tools/vt_dump.zig", target, optimize, options);
    vt_dump.root_module.addImport("vt", module(b, "src/vt.zig", target, optimize, options));
    b.step("tools", "Build the terminal emulator the test harness uses")
        .dependOn(&b.addInstallArtifact(vt_dump, .{}).step);

    const tests = b.addTest(.{ .root_module = module(b, "src/test.zig", target, optimize, options) });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);

    const release = b.step("release", "Build stripped binaries for every supported machine");
    for (release_targets) |query| {
        const resolved = b.resolveTargetQuery(query);
        const exe = executable(b, "archipel-remote", "src/main.zig", resolved, .ReleaseSafe, options);
        exe.root_module.strip = true;
        // Address randomization, which a plain static binary does not get.
        // It also moves the read-only-after-start data out of a segment that
        // is empty on disk, over which Rosetta fails on x86_64 Linux.
        if (query.os_tag.? == .linux) exe.pie = true;
        const dir = b.fmt("release/{s}-{s}", .{ @tagName(query.os_tag.?), @tagName(query.cpu_arch.?) });
        release.dependOn(&b.addInstallArtifact(exe, .{
            .dest_dir = .{ .override = .{ .custom = dir } },
        }).step);
    }
}

fn executable(
    b: *std.Build,
    name: []const u8,
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    options: *std.Build.Step.Options,
) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = name, .root_module = module(b, root, target, optimize, options) });
}

fn module(
    b: *std.Build,
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    options: *std.Build.Step.Options,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addOptions("build_options", options);
    // Lazy, so a missing Ghostty only downloads for steps that need it.
    if (b.lazyDependency("ghostty", .{
        .target = target,
        .optimize = optimize,
        .@"emit-lib-vt" = true,
        // Without these two the build asks Xcode for SDKs it never uses.
        .@"emit-xcframework" = false,
        .@"emit-macos-app" = false,
        // SIMD pulls in C++ (highway, simdutf) for throughput a remote shell
        // does not need, and a libc++ makes static musl binaries larger.
        .simd = false,
    })) |ghostty| mod.addImport("ghostty-vt", ghostty.module("ghostty-vt"));
    return mod;
}
