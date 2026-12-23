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

    // C interop. Zig 0.17 dropped `@cImport`; instead a translate-c build step
    // turns src/c.h into a Zig module we `@import("c")`. The libraries listed
    // here are linked into anything that imports it. libutil provides forkpty;
    // Xft goes through pkg-config so its freetype/fontconfig include paths are
    // found; fontconfig is called directly for per-glyph font fallback.
    const translate_c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    translate_c.linkSystemLibrary("util", .{});
    translate_c.linkSystemLibrary("X11", .{});
    translate_c.linkSystemLibrary("xft", .{ .use_pkg_config = .force });
    translate_c.linkSystemLibrary("fontconfig", .{});
    exe_mod.addImport("c", translate_c.createModule());

    const exe = b.addExecutable(.{
        .name = "zwarren",
        .root_module = exe_mod,
    });

    // Install the binary into zig-out/bin when running plain `zig build`.
    b.installArtifact(exe);

    // `zig build run [-- args...]` — build then execute, forwarding any args.
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Build and run zwarren");
    run_step.dependOn(&run_cmd.step);

    // `zig build test` — compile and run all `test { ... }` blocks.
    const tests = b.addTest(.{ .root_module = exe_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
