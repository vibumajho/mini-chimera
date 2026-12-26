const std = @import("std");
const builtin = @import("builtin");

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

/// raylib draw modules for the AU-host static library: rcore itself comes
/// from plugin/raylib/rcore_auhost.c (the custom platform backend, which
/// #includes the vendored rcore.c); raudio and GLFW stay out entirely.
const au_raylib_sources = [_][]const u8{
    "rshapes.c",
    "rtextures.c",
    "rtext.c",
};

var minimum_macos14 = false;

pub fn build(b: *std.Build) void {
    // The component build opts into a deployment floor explicitly; ordinary
    // standalone builds keep native target/framework discovery untouched.
    minimum_macos14 = b.option(bool, "min-macos14", "Use macOS 14 deployment target and SDKROOT framework paths") orelse false;
    const default_target: std.Target.Query = switch (builtin.target.os.tag) {
        .macos => if (minimum_macos14)
            .{ .os_version_min = .{ .semver = .{ .major = 14, .minor = 0, .patch = 0 } } }
        else
            .{},
        else => .{},
    };
    const target = b.standardTargetOptions(.{ .default_target = default_target });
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
    // ChimeraUI.h is part of the translation so the exported Zig API and
    // the shared UI consume the C header's own MCUIHost type.
    c_translate.addIncludePath(b.path("SwiftPackages/MiniChimera/Sources/ChimeraUI/include"));
    // virtual_midi.h (same directory as bindings.h) resolves relative to its
    // includer; the explicit path keeps the translation robust regardless.
    c_translate.addIncludePath(b.path("gui/src"));
    const c_bindings = c_translate.createModule();

    const gui_mod = b.createModule(.{
        .root_source_file = b.path("gui/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    gui_mod.addImport("c", c_bindings);
    gui_mod.addCSourceFile(.{ .file = b.path("gui/src/raygui_impl.c") });
    // Virtual-MIDI standalone destination: platform-free protocol/queue
    // (virtual_midi.c) plus the CoreMIDI shim (virtual_midi_coremidi.c,
    // clean stubs on non-macOS). Executable-only: plugin-ui never links
    // CoreMIDI or these objects.
    gui_mod.addCSourceFile(.{ .file = b.path("gui/src/virtual_midi.c") });
    gui_mod.addCSourceFile(.{ .file = b.path("gui/src/virtual_midi_coremidi.c") });
    if (target.result.os.tag == .macos) {
        gui_mod.linkFramework("CoreMIDI", .{});
        gui_mod.linkFramework("CoreFoundation", .{});
    }
    gui_mod.addIncludePath(b.path("vendor/raylib/src"));
    gui_mod.addIncludePath(b.path("vendor/raygui/src"));
    gui_mod.addIncludePath(b.path("engine/include"));
    // raygui_impl.c compiles the ChimeraUI raygui cursor-state exports.
    gui_mod.addIncludePath(b.path("SwiftPackages/MiniChimera/Sources/ChimeraUI/include"));
    gui_mod.linkLibrary(raylib);
    gui_mod.linkLibrary(engine);
    // virtual_midi.c's preview note math (vm_pout_*) calls log2f.
    linkMath(gui_mod, target);
    addSDKFrameworkPath(gui_mod);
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

    // ChimeraUI static library for the Audio Unit host (the principal's
    // final plugin format is an AU .component): the shared Zig UI exports
    // (gui/src/api.zig over gui/src/ui.zig), raygui compiled once, and a
    // project-owned custom raylib macOS backend — plugin/raylib/
    // rcore_auhost.c, which #includes the vendored rcore.c with no
    // PLATFORM_* macro (no GLFW) — plus the raylib draw modules. The build
    // defines SUPPORT_CUSTOM_FRAME_CONTROL=1 (the host drives frames) and
    // disables raudio (the AU renders audio itself). Unresolved engine
    // CATALOG/metadata symbols (the canonical chimera_phoneme_* catalog,
    // validity/category metadata, and chimera_parameter_name/unit/range —
    // instance-free functions the shared UI calls directly) are resolved by
    // the host, which links the engine
    // static library; the goal (verified by the direct-call audit in
    // gui/src/ui.zig) is zero unresolved chimera INSTANCE symbols here.
    // Installed as zig-out/lib/libChimeraUI.a; not part of the default
    // build.
    const plugin_ui_step = b.step("plugin-ui", "Build libChimeraUI.a: the shared Zig/raygui UI as a static library for the Audio Unit host");
    if (target.result.os.tag != .macos) {
        plugin_ui_step.dependOn(&b.addFail(b.fmt("plugin-ui: the AU-host raylib backend (plugin/raylib/rcore_auhost.c) targets macOS only (target: {s})", .{@tagName(target.result.os.tag)})).step);
    } else {
        const plugin_mod = b.createModule(.{
            .root_source_file = b.path("gui/src/api.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            // The AU host links this library with Swift/clang, not Zig, so
            // no Zig UBSan runtime is available at that final link: C UB
            // detection must be off (it would leave unresolved
            // __ubsan_handle_* symbols in the archive).
            .sanitize_c = .off,
        });
        plugin_mod.addImport("c", c_bindings);
        plugin_mod.addCSourceFile(.{ .file = b.path("gui/src/raygui_impl.c") });
        // The custom backend: rcore.c + rlgl + raymath + the platform
        // functions all come from this one TU.
        plugin_mod.addCSourceFile(.{ .file = b.path("plugin/raylib/rcore_auhost.c") });
        plugin_mod.addCSourceFiles(.{
            .root = b.path("vendor/raylib/src"),
            .files = &au_raylib_sources,
        });
        plugin_mod.addIncludePath(b.path("vendor/raylib/src"));
        plugin_mod.addIncludePath(b.path("vendor/raygui/src"));
        plugin_mod.addIncludePath(b.path("engine/include"));
        plugin_mod.addIncludePath(b.path("SwiftPackages/MiniChimera/Sources/ChimeraUI/include"));
        // No PLATFORM_* macro: rcore_auhost.c IS the platform backend.
        plugin_mod.addCMacro("GRAPHICS_API_OPENGL_33", "");
        plugin_mod.addCMacro("SUPPORT_CUSTOM_FRAME_CONTROL", "1");
        plugin_mod.addCMacro("SUPPORT_MODULE_RSHAPES", "1");
        plugin_mod.addCMacro("SUPPORT_MODULE_RTEXTURES", "1");
        plugin_mod.addCMacro("SUPPORT_MODULE_RTEXT", "1");
        plugin_mod.addCMacro("SUPPORT_MODULE_RMODELS", "0");
        plugin_mod.addCMacro("SUPPORT_MODULE_RAUDIO", "0");
        plugin_mod.addCMacro("SUPPORT_GESTURES_SYSTEM", "0");
        plugin_mod.addCMacro("SUPPORT_MOUSE_GESTURES", "0");
        plugin_mod.addCMacro("SUPPORT_SCREEN_CAPTURE", "0");
        plugin_mod.addCMacro("SUPPORT_AUTOMATION_EVENTS", "0");
        // GL procs load through CoreFoundation's com.apple.opengl bundle
        // (see rcore_auhost.c); no OpenGL framework linkage here.
        plugin_mod.linkFramework("CoreFoundation", .{});
        addSDKFrameworkPath(plugin_mod);

        const plugin_ui = b.addLibrary(.{
            .name = "ChimeraUI",
            .linkage = .static,
            .root_module = plugin_mod,
        });
        plugin_ui_step.dependOn(&b.addInstallArtifact(plugin_ui, .{}).step);
    }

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

    // Virtual-MIDI standalone protocol test executable: built here (it links
    // only the platform-free virtual_midi.c — no CoreMIDI, no engine), but its
    // scenarios are never run by the build system itself. `zig build
    // test-virtual-midi` builds it once and hands the binary to the standard
    // Python runner, which fans the scenarios out in parallel exactly like
    // the engine's `test` step.
    const vm_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    vm_test_mod.addIncludePath(b.path("gui/src"));
    vm_test_mod.addCSourceFile(.{ .file = b.path("gui/src/virtual_midi.c") });
    vm_test_mod.addCSourceFile(.{ .file = b.path("gui/tests/test_virtual_midi.c") });
    // virtual_midi.c's preview note math (vm_pout_*) calls log2f; still no
    // CoreMIDI shim, engine or framework linkage here.
    linkMath(vm_test_mod, target);
    const vm_test_exe = b.addExecutable(.{
        .name = "virtual_midi_test",
        .root_module = vm_test_mod,
    });

    const vm_test_step = b.step("test-virtual-midi", "Build the virtual-MIDI protocol test executable once, then run Scripts/run_tests.py over it");
    const vm_runner = b.addSystemCommand(&.{
        "uv",
        "run",
        "--no-project",
        "python3",
        "Scripts/run_tests.py",
    });
    vm_runner.cwd = b.path(".");
    vm_runner.addArtifactArg(vm_test_exe);
    vm_runner.step.dependOn(&vm_test_exe.step);
    vm_test_step.dependOn(&vm_runner.step);

    // Virtual-MIDI <-> engine integration test (the REAL VirtualMidi
    // arbitration/apply path in gui/src/virtual_midi.zig driving a real
    // engine instance and asserting rendered audio — not the C note machine
    // alone). No window, audio device or
    // CoreMIDI client: the recorder stand-in (gui/tests/
    // vm_engine_test_shim.c) is linked INSTEAD of the CoreMIDI shim, so
    // vm_send captures every staged output message in-process (asserted by
    // (d)/(e)) while nothing leaves the process, and destination traffic is
    // fed exactly where the read proc delivers it — vm_parser_bytes into the
    // shared queue. Bounded: a handful of short renders, well under the
    // 20-second budget. Runs directly (one deterministic flow — no scenario
    // fan-out needed).
    // Proofs: (a) an ordinary channel-1 note-on starts the engine and
    // renders nonzero samples and its note-off stops it, (b) an output-armed
    // preview keeps sounding when its own emitted note-on/note-off return
    // through an external loop (the echo-suppression gate,
    // vm_pout_echo_suppress, keeps them from the note machine), (c)
    // later playback of that same recorded note still starts once the
    // preview has ended (self-disarm), (d) an output-armed accepted preview
    // start records the CURRENT phoneme's canonical IPA dictionary-127 NRPN
    // snapshot BEFORE the bend and the note-on — resolved from the very
    // symbol the preview started with, the protocol's plain six-message
    // transaction (no placeholder, and no RPN Pitch Bend Sensitivity setup:
    // receivers keep their own standard ±2 range) — with ONE recording gap
    // after the flushed snapshot + bend and before the note-on, and (e)
    // replaying the recorded A->B->C stream from a foreign standalone state
    // applies the initial A before anything sounds and then B/C in order
    // (the D->B->C initial-pronunciation regression), plus (f) the
    // unused-zero no-op contract itself: a CC38 value 0 under the IPA
    // dictionary and any unknown dictionary (the retired placeholder's
    // dictionary 0 / value 0 pair included) change no selected phoneme,
    // articulation, mirror, owner or output (value 0 never resolves to AA).
    const vm_engine_test_mod = b.createModule(.{
        .root_source_file = b.path("gui/src/vm_engine_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    vm_engine_test_mod.addImport("c", c_bindings);
    vm_engine_test_mod.addCSourceFile(.{ .file = b.path("gui/src/virtual_midi.c") });
    // The recorder stand-in instead of virtual_midi_coremidi.c: the test
    // asserts the output planners' exact staged stream and stays
    // CoreMIDI-free (no framework linkage, any platform).
    vm_engine_test_mod.addCSourceFile(.{ .file = b.path("gui/tests/vm_engine_test_shim.c") });
    // The shim's quoted #include "virtual_midi.h" does not resolve against
    // gui/tests/: the platform-free header lives in gui/src.
    vm_engine_test_mod.addIncludePath(b.path("gui/src"));
    vm_engine_test_mod.linkLibrary(engine);
    // virtual_midi.c's preview note math (vm_pout_*) calls log2f.
    linkMath(vm_engine_test_mod, target);
    const vm_engine_test = b.addExecutable(.{
        .name = "vm_engine_test",
        .root_module = vm_engine_test_mod,
    });

    const vm_engine_test_step = b.step("test-vm-engine", "Build and run the VirtualMidi+engine integration test (echo-suppression and preview-snapshot proofs)");
    const vm_engine_run = b.addRunArtifact(vm_engine_test);
    vm_engine_test_step.dependOn(&vm_engine_run.step);

    // UI gesture-bracket regression test (the undo-granularity contract:
    // ONE grid-slider engagement is ONE parameter_gesture bracket — the
    // first changed value begins it, every further changed value flows
    // inside it, release/cancel ends it exactly once). Drives the REAL
    // App's gesture state machine over a recording MCUIHost stand-in
    // (gui/src/ui_gesture_test.zig), calling the gesture functions
    // exactly where drawControls and the release/cancel paths call them.
    // Headless (no window, no GL, no input): raylib is linked only so
    // ui.create's one-time raygui style setup resolves — no draw or input
    // function runs. Runs directly (one deterministic flow — no scenario
    // fan-out needed).
    const ui_gesture_test_mod = b.createModule(.{
        .root_source_file = b.path("gui/src/ui_gesture_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ui_gesture_test_mod.addImport("c", c_bindings);
    ui_gesture_test_mod.addCSourceFile(.{ .file = b.path("gui/src/raygui_impl.c") });
    ui_gesture_test_mod.addIncludePath(b.path("vendor/raylib/src"));
    ui_gesture_test_mod.addIncludePath(b.path("vendor/raygui/src"));
    ui_gesture_test_mod.addIncludePath(b.path("engine/include"));
    ui_gesture_test_mod.addIncludePath(b.path("SwiftPackages/MiniChimera/Sources/ChimeraUI/include"));
    ui_gesture_test_mod.linkLibrary(raylib);
    ui_gesture_test_mod.linkLibrary(engine);
    linkMath(ui_gesture_test_mod, target);
    const ui_gesture_test = b.addExecutable(.{
        .name = "ui_gesture_test",
        .root_module = ui_gesture_test_mod,
    });

    const ui_gesture_test_step = b.step("test-ui-gesture", "Build and run the UI gesture-bracket regression test (one slider engagement = one parameter_gesture bracket)");
    const ui_gesture_run = b.addRunArtifact(ui_gesture_test);
    ui_gesture_test_step.dependOn(&ui_gesture_run.step);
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

    addSDKFrameworkPath(mod);
    return b.addLibrary(.{
        .name = "raylib",
        .linkage = .static,
        .root_module = mod,
    });
}

/// When the component build supplies SDKROOT and a minimum macOS version,
/// Zig's otherwise-native resolver also needs the SDK's explicit framework path.
fn addSDKFrameworkPath(mod: *std.Build.Module) void {
    if (!minimum_macos14) return;
    // Zig prefixes this with --sysroot; an absolute SDK path would be doubled.
    mod.addFrameworkPath(.{ .cwd_relative = "/System/Library/Frameworks" });
}

/// libm is separate on Linux; on macOS and the BSDs math lives in libSystem.
fn linkMath(mod: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (target.result.os.tag == .linux) mod.linkSystemLibrary("m", .{});
}
