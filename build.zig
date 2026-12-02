const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Desktop / CLI executable
    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{
        .name = "phira-downloader",
        .root_module = root_module,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run phira-downloader");
    run_step.dependOn(&run_cmd.step);

    // Unit tests
    const exe_tests = b.addTest(.{
        .root_module = root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_tests.step);

    // iOS static library (libphira_downloader.a)
    const ios_mod = b.createModule(.{
        .root_source_file = b.path("src/ffi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = true,
    });
    const ios_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "phira_downloader",
        .root_module = ios_mod,
    });
    ios_lib.bundle_compiler_rt = true;
    const install_ios = b.addInstallArtifact(ios_lib, .{});
    const ios_step = b.step("lib-ios", "Build static library for iOS");
    ios_step.dependOn(&install_ios.step);

    // Android JNI shared library (libphira_downloader.so), stripped & 16KB page-aligned by default
    const android_mod = b.createModule(.{
        .root_source_file = b.path("src/ffi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = true,
    });
    android_mod.addCSourceFile(.{
        .file = b.path("mobile/android/jni_bridge.c"),
        .flags = &.{"-Os"},
    });
    const android_lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "phira_downloader",
        .root_module = android_mod,
    });
    android_lib.link_z_max_page_size = 16384;
    const install_android = b.addInstallArtifact(android_lib, .{});
    const android_step = b.step("lib-android", "Build JNI shared library for Android");
    android_step.dependOn(&install_android.step);
}
