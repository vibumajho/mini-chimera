const std = @import("std");

/// The C engine (another workspace member owns these sources): the public API
/// is engine/include/chimera.h, the implementation lives in engine/src.
/// Built as one static library with CH_DOUBLE=1 (ch_real is double) and never
/// fast-math.
const engine_sources = [_][]const u8{
    "ch_voice.c",
    "ch_tract.c",
    "ch_control.c",
    "ch_profile.c",
    "ch_phoneme.c",
    "chimera.c",
};

/// raylib 6.0 (zlib), compiled directly from the pinned submodule
/// vendor/raylib for the desktop GLFW platform. raylib ships its own
/// build.zig, but it targets Zig 0.16 and does not compile under 0.17.1
/// (findProgram and build_root API drift), so this build repeats the parts its
/// build.zig would have done. Only the modules the GUI uses are enabled;
/// raylib's optional raygui integration is not used at all — raygui 5.0 is
/// compiled exactly once, in gui/src/raygui_impl.c.
const raylib_sources = [_][]const u8{
    "rcore.c",
    "rshapes.c",
    "rtextures.c",
    "rtext.c",
    "raudio.c",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const raylib = buildRaylib(b, target, optimize);

    const engine_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    engine_mod.addCMacro("CH_DOUBLE", "1");
    engine_mod.addIncludePath(b.path("engine/include"));
    engine_mod.addCSourceFiles(.{
        .root = b.path("engine/src"),
        .files = &engine_sources,
    });
    linkMath(engine_mod, target);
    const engine = b.addLibrary(.{
        .name = "chimera",
        .linkage = .static,
        .root_module = engine_mod,
    });

    // Desktop GUI: Zig main + the single raygui translation unit, linked
    // against the engine static library and raylib. The C declarations for
    // Zig come from one translate-c module over gui/src/bindings.h.
    const c_translate = b.addTranslateC(.{
        .root_source_file = b.path("gui/src/bindings.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_translate.addIncludePath(b.path("vendor/raylib/src"));
    c_translate.addIncludePath(b.path("vendor/raygui/src"));
    c_translate.addIncludePath(b.path("engine/include"));

    const gui_mod = b.createModule(.{
        .root_source_file = b.path("gui/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    gui_mod.addImport("c", c_translate.createModule());
    gui_mod.addCSourceFile(.{ .file = b.path("gui/src/raygui_impl.c") });
    gui_mod.addIncludePath(b.path("vendor/raylib/src"));
    gui_mod.addIncludePath(b.path("vendor/raygui/src"));
    gui_mod.addIncludePath(b.path("engine/include"));
    gui_mod.linkLibrary(raylib);
    gui_mod.linkLibrary(engine);
    const gui = b.addExecutable(.{
        .name = "mini-chimera",
        .root_module = gui_mod,
    });
    b.installArtifact(gui);

    const run_step = b.step("run", "Build and run the desktop GUI");
    const run_cmd = b.addRunArtifact(gui);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    // Engine scenario test executable: built here, but its scenarios are never
    // run by the build system itself. `zig build test` builds it once and hands
    // the binary to the standard-library Python runner, which fans the
    // scenarios out in parallel.
    const test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addCMacro("CH_DOUBLE", "1");
    test_mod.addIncludePath(b.path("engine/include"));
    // test_engine.c also includes engine-internal headers from engine/src.
    test_mod.addIncludePath(b.path("engine/src"));
    test_mod.addCSourceFile(.{ .file = b.path("engine/tests/test_engine.c") });
    test_mod.linkLibrary(engine);
    linkMath(test_mod, target);
    const test_exe = b.addExecutable(.{
        .name = "chimera_test",
        .root_module = test_mod,
    });

    const test_step = b.step("test", "Build the engine test executable once, then run Scripts/run_tests.py over it");
    const runner = b.addSystemCommand(&.{
        "uv",
        "run",
        "--no-project",
        "python3",
        "Scripts/run_tests.py",
    });
    runner.cwd = b.path(".");
    runner.addArtifactArg(test_exe);
    runner.step.dependOn(&test_exe.step);
    test_step.dependOn(&runner.step);
}

fn buildRaylib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addCMacro("_GNU_SOURCE", "");
    mod.addCMacro("GL_SILENCE_DEPRECATION", "199309L");
    mod.addCMacro("PLATFORM_DESKTOP_GLFW", "");
    mod.addCMacro("GRAPHICS_API_OPENGL_33", "");
    mod.addCMacro("SUPPORT_MODULE_RSHAPES", "1");
    mod.addCMacro("SUPPORT_MODULE_RTEXTURES", "1");
    mod.addCMacro("SUPPORT_MODULE_RTEXT", "1");
    mod.addCMacro("SUPPORT_MODULE_RMODELS", "0"); // no 3D models in the GUI
    mod.addCMacro("SUPPORT_MODULE_RAUDIO", "1");
    mod.addIncludePath(b.path("vendor/raylib/src/platforms"));
    mod.addIncludePath(b.path("vendor/raylib/src/external/glfw/include"));

    mod.addCSourceFiles(.{
        .root = b.path("vendor/raylib/src"),
        .files = &raylib_sources,
    });
    // On macOS rglfw.c includes Objective-C code.
    if (target.result.os.tag == .macos) {
        mod.addCSourceFile(.{
            .file = b.path("vendor/raylib/src/rglfw.c"),
            .flags = &.{ "-std=c99", "-ObjC" },
        });
        mod.linkFramework("Foundation", .{});
        mod.linkFramework("CoreServices", .{});
        mod.linkFramework("CoreGraphics", .{});
        mod.linkFramework("AppKit", .{});
        mod.linkFramework("IOKit", .{});
    } else {
        mod.addCSourceFile(.{
            .file = b.path("vendor/raylib/src/rglfw.c"),
            .flags = &.{"-std=c99"},
        });
        switch (target.result.os.tag) {
            .linux => {
                mod.linkSystemLibrary("GL", .{});
                mod.linkSystemLibrary("X11", .{});
                mod.linkSystemLibrary("Xrandr", .{});
                mod.linkSystemLibrary("Xinerama", .{});
                mod.linkSystemLibrary("Xi", .{});
                mod.linkSystemLibrary("Xcursor", .{});
            },
            .windows => {
                mod.linkSystemLibrary("opengl32", .{});
                mod.linkSystemLibrary("winmm", .{});
                mod.linkSystemLibrary("gdi32", .{});
            },
            .freebsd, .openbsd, .netbsd, .dragonfly => {
                mod.linkSystemLibrary("GL", .{});
            },
            else => @panic("raylib desktop build: unsupported target OS"),
        }
    }

    return b.addLibrary(.{
        .name = "raylib",
        .linkage = .static,
        .root_module = mod,
    });
}

/// libm is separate on Linux; on macOS and the BSDs math lives in libSystem.
fn linkMath(mod: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (target.result.os.tag == .linux) mod.linkSystemLibrary("m", .{});
}
