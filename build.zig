// build.zig — the build script for zwarren.
//
// `zig build` runs the `build` function below. It does NOT compile anything
// directly; instead it *describes* a build graph (which artifacts exist, what
// they depend on) that Zig's build runner then executes and caches. Think of it
// as configuration-as-code rather than a Makefile of shell commands.
//
// Useful commands once this file exists:
//   zig build            # compile zwarren into zig-out/bin/zwarren
//   zig build run -- ls  # build, then run it with arguments after `--`
//   zig build test       # run every `test { ... }` block in the source

const std = @import("std");

pub fn build(b: *std.Build) void {
    // Let the user pick the target (default: native) and optimization level
    // (default: Debug). These show up in `zig build --help`.
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // A "module" is a set of source files compiled together with some options.
    // Our whole program lives under src/main.zig, which @imports the other files.
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    // We use libc for the POSIX terminal/PTY functions (forkpty, ioctl, ...).
    // `link_libc` makes the C standard library available to @cImport, and
    // linking `util` provides forkpty/openpty on Linux (it lives in libutil).
    exe_mod.link_libc = true;
    exe_mod.linkSystemLibrary("util", .{});

    // The GUI backend (src/x11.zig) needs X11 and Xft. We resolve these through
    // pkg-config, which also supplies Xft's include paths (it pulls in
    // freetype/fontconfig headers).
    exe_mod.linkSystemLibrary("X11", .{});
    exe_mod.linkSystemLibrary("xft", .{ .use_pkg_config = .force });
    // We call fontconfig directly for per-glyph font fallback, so link it
    // explicitly (Xft's pkg-config line doesn't pull it in for our own refs).
    exe_mod.linkSystemLibrary("fontconfig", .{});

    const exe = b.addExecutable(.{
        .name = "zwarren",
        .root_module = exe_mod,
    });

    // Install the binary into zig-out/bin when running plain `zig build`.
    b.installArtifact(exe);

    // `zig build run [-- args...]` — build then execute, forwarding any args.
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Build and run zwarren");
    run_step.dependOn(&run_cmd.step);

    // `zig build test` — compile and run all `test { ... }` blocks.
    const tests = b.addTest(.{ .root_module = exe_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
